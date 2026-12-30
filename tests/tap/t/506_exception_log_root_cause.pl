#!/usr/bin/env perl
#
# 506_exception_log_root_cause.pl - root cause and local tuple of discarded entries
#
# tier: pr
#
# When transdiscard or sub_disable replays a failed transaction, every
# operation gets a spock.exception_log row, but only the one that failed
# carries the error itself; the others are collateral and must still lead
# the operator to the cause.  The test asserts three things about those
# rows.  A failure attributable to a row: the collateral rows point at the
# failed action's number.  A failure at COMMIT (a deferred constraint
# trigger that exists only on the subscriber): no action matches, so the
# rows carry the captured error text instead of a dangling action number,
# the transaction is discarded and apply goes on.  A failed INSERT after
# an applied UPDATE in the same transaction (the INSERT fails evaluating a
# subscriber-only column default): its row has no local tuple, because the
# UPDATE's local tuple must not be logged as the INSERT's or dereferenced
# after its memory was released.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(
    create_cluster destroy_cluster psql psql_or_bail scalar_query
    set_guc sub_create sync_nodes wait_for_exception_log wait_for_sub_status
    wait_for_row apply_worker_pid poll_query_until log_offset log_since
);

create_cluster(2, 'two-node cluster');

psql_or_bail(1, q{
    SET spock.enable_ddl_replication = off;
    CREATE TABLE rowfail (id int PRIMARY KEY, val text);
    CREATE TABLE commitfail (id int PRIMARY KEY, k int);
    CREATE TABLE a (id int PRIMARY KEY, v text);
    CREATE TABLE b (id int PRIMARY KEY, v text);
    SELECT spock.repset_add_table('default', t)
      FROM unnest(ARRAY['rowfail', 'commitfail', 'a', 'b']) t;
    INSERT INTO a SELECT g, 'orig' FROM generate_series(1, 3) g;
});

# Subscriber-only guards.  ENABLE ALWAYS so they fire under the apply
# worker's session_replication_role = replica; a deferred UNIQUE or FK
# constraint would not, because replica role suppresses those checks.
psql_or_bail(2, q{
    CREATE TABLE rowfail (id int PRIMARY KEY, val text);
    CREATE FUNCTION rowfail_guard() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
        IF NEW.val = 'bad' THEN
            RAISE EXCEPTION 'boom on row %', NEW.id;
        END IF;
        RETURN NEW;
    END $$;
    CREATE TRIGGER rowfail_guard_trg BEFORE INSERT ON rowfail
        FOR EACH ROW EXECUTE FUNCTION rowfail_guard();
    ALTER TABLE rowfail ENABLE ALWAYS TRIGGER rowfail_guard_trg;

    CREATE TABLE commitfail (id int PRIMARY KEY, k int);
    CREATE FUNCTION commitfail_guard() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
        IF NEW.k = 5 THEN
            RAISE EXCEPTION 'deferred boom at commit for k=%', NEW.k;
        END IF;
        RETURN NULL;
    END $$;
    CREATE CONSTRAINT TRIGGER commitfail_guard_trg AFTER INSERT ON commitfail
        DEFERRABLE INITIALLY DEFERRED
        FOR EACH ROW EXECUTE FUNCTION commitfail_guard();
    ALTER TABLE commitfail ENABLE ALWAYS TRIGGER commitfail_guard_trg;

    CREATE TABLE a (id int PRIMARY KEY, v text);
    CREATE TABLE b (id int PRIMARY KEY, v text, c int DEFAULT (1/0));
    INSERT INTO a SELECT g, 'orig' FROM generate_series(1, 3) g;
});

set_guc(2, 'spock.exception_behaviour', 'transdiscard');
set_guc(2, 'spock.exception_logging', 'all');
sub_create(2, 'sub_n1_n2', 1, sync_structure => 0, sync_data => 0);
psql_or_bail(1, "INSERT INTO rowfail VALUES (0, 'seed')");
ok(sync_nodes(1, 2), 'a clean transaction replicates before any exception');

# error_message of the row whose remote tuple has $att = $value.
sub message_of {
    my ($table, $att, $value) = @_;
    my ($rc, $out) = psql(2,
        "SELECT error_message FROM spock.exception_log e " .
        "WHERE table_name = '$table' AND EXISTS (SELECT 1 FROM jsonb_array_elements(remote_new_tup) t " .
        "WHERE t->>'attname' = '$att' AND t->>'value' = '$value')");
    return $out;
}

note('a failure attributable to a row: collateral rows point at it');
psql_or_bail(1, "INSERT INTO rowfail VALUES (1, 'good'), (2, 'bad')");
ok(wait_for_exception_log(2, "table_name = 'rowfail' AND remote_new_tup::text LIKE '%good%'"),
    'the row that did not fail is logged as collateral');
ok(sync_nodes(1, 2), 'apply continues after the discard');
like(message_of('rowfail', 'val', 'bad'), qr/^\[SQLSTATE P0001\] boom on row 2$/,
     'the failed row carries the trigger error');
# BEGIN is action 1, the first INSERT action 2, the failed one action 3.
like(message_of('rowfail', 'val', 'good'),
     qr/^transdiscard: tuple discarded due to exception at command_counter 3$/,
     'the collateral row points at the failed action');
is(scalar_query(2, "SELECT count(*) FROM rowfail WHERE id IN (1, 2)"), '0',
    'neither row of the discarded transaction is applied');

note('a failure at COMMIT: collateral rows carry the captured error');
psql_or_bail(1, "INSERT INTO commitfail VALUES (1, 5)");
ok(wait_for_exception_log(2, "table_name = 'commitfail'", 60),
    'the commit-time failure is logged');
ok(sync_nodes(1, 2), 'apply continues after the commit-time discard');
like(message_of('commitfail', 'k', '5'),
     qr/^transdiscard: tuple discarded due to exception: \[SQLSTATE P0001\] deferred boom at commit for k=5$/,
     'the row carries the captured commit-time error, not a dangling action number');
is(scalar_query(2, "SELECT count(*) FROM commitfail"), '0',
    'the transaction that failed at commit is discarded');
psql_or_bail(1, "INSERT INTO commitfail VALUES (10, 100)");
ok(wait_for_row(2, 'commitfail', 'id = 10', 60),
    'the next transaction is applied after the commit-time discard');
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating'),
    'subscription keeps replicating');

note('a failed INSERT after an applied UPDATE logs no local tuple');
# A running apply worker adopts a reloaded setting only when its SIGHUP
# arrives; restart it instead so each behaviour is certainly in effect.
sub use_behaviour {
    my ($behaviour) = @_;
    set_guc(2, 'spock.exception_behaviour', $behaviour);
    my $old = apply_worker_pid(2, 'sub_n1_n2');
    psql_or_bail(2, "SELECT pg_terminate_backend($old)");
    return poll_query_until(2,
        "SELECT count(*) = 1 FROM pg_stat_activity WHERE application_name LIKE 'spock apply %' AND pid <> $old",
        't', 60) && wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 60);
}

my $row = 0;
for my $behaviour ('discard', 'transdiscard') {
    $row++;
    ok(use_behaviour($behaviour), "$behaviour: apply worker restarted with the setting");
    psql_or_bail(2, "TRUNCATE spock.exception_log");
    my $off = log_offset(2);
    psql_or_bail(1, "BEGIN; UPDATE a SET v = 'upd$row' WHERE id = $row; INSERT INTO b VALUES ($row, 'x'); COMMIT");
    ok(wait_for_exception_log(2, "table_name = 'b' AND operation = 'INSERT'", 60),
        "$behaviour: the failed INSERT is logged");
    ok(sync_nodes(1, 2), "$behaviour: apply continues");
    like(message_of('b', 'id', $row), qr/^\[SQLSTATE 22012\] division by zero$/,
         "$behaviour: the INSERT row carries the default's error");
    is(scalar_query(2, "SELECT count(*) FROM spock.exception_log WHERE table_name = 'b' AND local_tup IS NULL"),
       '1', "$behaviour: the INSERT row has no local tuple");
    unlike(log_since(2, $off), qr/terminated by signal/, "$behaviour: the apply worker did not crash");
}
is(scalar_query(2, "SELECT v FROM a WHERE id = 1"), 'upd1',
    'discard: the UPDATE before the failed INSERT was applied');
is(scalar_query(2, "SELECT v FROM a WHERE id = 2"), 'orig',
    'transdiscard: the UPDATE before the failed INSERT was discarded with the transaction');
is(scalar_query(2, "SELECT count(*) FROM spock.exception_log WHERE table_name = 'a' AND local_tup IS NULL"),
   '1', 'transdiscard: the replay runs no DML, so the UPDATE row has no local tuple either');

destroy_cluster('teardown');
done_testing();
