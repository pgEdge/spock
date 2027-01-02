#!/usr/bin/env perl
#
# 504_exception_subscription_disable_recovery.pl - recovering a subscription that sub_disable stopped
#
# tier: pr
#
# Under exception_behaviour = sub_disable a failed transaction disables the
# subscription and spock.exception_log gets a SUB_DISABLE row naming the
# skip LSN.  The operator repairs the cause, passes that LSN to
# sub_alter_skiplsn() and re-enables the subscription; the worker skips the
# recorded transaction, clears sub_skip_lsn and continues.  The test drives
# this for a table missing on the subscriber and for an UPDATE of a missing
# row, then the two failures that must not disable a subscription or crash
# the worker: an UPDATE conflict followed by a missing relation (a local
# tuple pointer left over from the conflict must not be dereferenced), and
# a connection-class error after BEGIN, whose retransmission must be applied
# normally rather than treated as exception replay.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(
    create_cluster destroy_cluster psql_or_bail scalar_query set_guc
    sub_create sync_nodes wait_for_exception_log wait_for_sub_status
    wait_for_row sub_skip_failed_xact apply_worker_pid log_offset log_since
    wait_for_log
);

create_cluster(2, 'two-node cluster');

psql_or_bail(1, q{
    SET spock.enable_ddl_replication = off;
    CREATE TABLE missing_rel (id serial PRIMARY KEY, val text);
    CREATE TABLE missing_row (id int PRIMARY KEY, k bigint);
    CREATE TABLE after_conflict (id int PRIMARY KEY, val text);
    CREATE TABLE retransmit (id int PRIMARY KEY, val text);
    SELECT spock.repset_add_table('default', t)
      FROM unnest(ARRAY['missing_rel', 'missing_row', 'after_conflict', 'retransmit']) t;
});
psql_or_bail(2, q{
    CREATE TABLE missing_rel (id serial PRIMARY KEY, val text);
    CREATE TABLE missing_row (id int PRIMARY KEY, k bigint);
    CREATE TABLE after_conflict (id int PRIMARY KEY, val text);
    CREATE TABLE retransmit (id int PRIMARY KEY, val text);
});

set_guc(2, 'spock.exception_behaviour', 'sub_disable');
sub_create(2, 'sub_n1_n2', 1, sync_structure => 0, sync_data => 0);

sub sub_enabled {
    return scalar_query(2, "SELECT sub_enabled FROM spock.subscription WHERE sub_name = 'sub_n1_n2'");
}

sub skip_lsn_cleared {
    return scalar_query(2, "SELECT sub_skip_lsn = '0/0'::pg_lsn FROM spock.subscription WHERE sub_name = 'sub_n1_n2'");
}

note('replication works before anything fails');
psql_or_bail(1, "INSERT INTO missing_rel (val) VALUES ('baseline')");
psql_or_bail(1, "INSERT INTO missing_row VALUES (1, 100), (2, 200)");
ok(sync_nodes(1, 2), 'seed rows replicate');
is(scalar_query(2, "SELECT count(*) FROM missing_rel"), '1', 'seed row is on the subscriber');
is(sub_enabled(), 't', 'subscription is enabled');
is(skip_lsn_cleared(), 't', 'sub_skip_lsn starts cleared');

note('a table missing on the subscriber disables the subscription');
psql_or_bail(2, "DROP TABLE missing_rel");
psql_or_bail(1, "INSERT INTO missing_rel (val) VALUES ('first_failure')");
psql_or_bail(1, "INSERT INTO missing_rel (val) VALUES ('second_failure')");
ok(wait_for_sub_status(2, 'sub_n1_n2', 'disabled'),
    'subscription is disabled after the missing relation');
is(sub_enabled(), 'f', 'sub_enabled is false');
ok(wait_for_exception_log(2, "error_message LIKE '%can''t find relation%'", 10),
    'exception_log records the missing relation');
is(scalar_query(2, "SELECT count(*) FROM spock.exception_log WHERE operation = 'SUB_DISABLE'"),
   '1', 'exception_log has one SUB_DISABLE row');

note('recovery: recreate the table, skip the transaction, enable');
psql_or_bail(2, "CREATE TABLE missing_rel (id serial PRIMARY KEY, val text)");
my $lsn = sub_skip_failed_xact(2, 'sub_n1_n2');
ok($lsn ne '', "subscription replicates again after skipping $lsn");
is(sub_enabled(), 't', 'sub_enabled is true again');
psql_or_bail(1, "INSERT INTO missing_rel (val) VALUES ('after_recovery')");
ok(sync_nodes(1, 2), 'replication continues after recovery');
is(scalar_query(2, "SELECT string_agg(val, ',' ORDER BY id) FROM missing_rel"),
   'second_failure,after_recovery',
   'only the transaction named by the skip LSN was skipped; the next one and later ones apply');
is(skip_lsn_cleared(), 't', 'sub_skip_lsn is cleared after the skip');
ok(apply_worker_pid(2, 'sub_n1_n2') ne '', 'an apply worker is running');

note('an UPDATE of a row missing on the subscriber disables the subscription');
psql_or_bail(2, "TRUNCATE spock.exception_log");
psql_or_bail(2, "BEGIN; SELECT spock.repair_mode(true); DELETE FROM missing_row WHERE id = 1; COMMIT");
psql_or_bail(1, "UPDATE missing_row SET k = 1000 WHERE id = 1");
ok(wait_for_sub_status(2, 'sub_n1_n2', 'disabled'), 'subscription is disabled after the missing row');
is(scalar_query(2,
       "SELECT count(*) FROM spock.exception_log WHERE operation = 'UPDATE' AND table_name = 'missing_row'"),
   '1', 'exception_log records the failed UPDATE');
$lsn = sub_skip_failed_xact(2, 'sub_n1_n2');
ok($lsn ne '', "subscription replicates again after skipping $lsn");
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 10),
    'subscription stays replicating: the skipped transaction does not disable it again');
is(skip_lsn_cleared(), 't', 'sub_skip_lsn is cleared after the skip');
psql_or_bail(1, "INSERT INTO missing_row VALUES (3, 300)");
ok(sync_nodes(1, 2), 'replication continues after the second recovery');
is(scalar_query(2, "SELECT k FROM missing_row WHERE id = 3"), '300', 'the next row replicates with its value');
is(scalar_query(2, "SELECT count(*) FROM missing_row WHERE id = 1"), '0',
    'the skipped UPDATE did not resurrect the missing row');

note('a missing relation right after an INSERT conflict is handled without a crash');
psql_or_bail(2, "INSERT INTO after_conflict VALUES (1, 'subscriber_row')");
psql_or_bail(1, "INSERT INTO after_conflict VALUES (1, 'provider_row')");
ok(sync_nodes(1, 2), 'the conflicting INSERT is resolved and applied');
my $off = log_offset(2);
psql_or_bail(2, "DROP TABLE after_conflict");
psql_or_bail(1, "INSERT INTO after_conflict VALUES (2, 'missing_relation')");
ok(wait_for_sub_status(2, 'sub_n1_n2', 'disabled'),
    'subscription is disabled by the missing relation, not crashed');
unlike(log_since(2, $off), qr/terminated by signal|terminating any other active server processes/,
    'no backend crash in the server log');
psql_or_bail(2, "CREATE TABLE after_conflict (id int PRIMARY KEY, val text)");
ok(sub_skip_failed_xact(2, 'sub_n1_n2') ne '', 'subscription recovers once more');

note('a connection-class error after BEGIN is retransmitted, not replayed as an exception');
# Sequence increments are non-transactional, so SQLSTATE 08006 is raised
# only on the first apply attempt.  ENABLE REPLICA restricts the trigger to
# the apply worker.
psql_or_bail(2, q{
    CREATE SEQUENCE fail_once;
    CREATE FUNCTION fail_once() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
        IF nextval('fail_once') = 1 THEN
            RAISE EXCEPTION 'injected provider connection loss' USING ERRCODE = '08006';
        END IF;
        RETURN NEW;
    END $$;
    CREATE TRIGGER fail_once_trg BEFORE INSERT ON retransmit
        FOR EACH ROW EXECUTE FUNCTION fail_once();
    ALTER TABLE retransmit ENABLE REPLICA TRIGGER fail_once_trg;
});
$off = log_offset(2);
my $worker = apply_worker_pid(2, 'sub_n1_n2');
psql_or_bail(1, "INSERT INTO retransmit VALUES (1, 'must survive reconnect')");
ok(wait_for_row(2, 'retransmit', 'id = 1', 60),
    'the retransmitted transaction is applied after the worker restart');
is(sub_enabled(), 't', 'subscription stays enabled');
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating'), 'subscription returns to replicating');
isnt(apply_worker_pid(2, 'sub_n1_n2'), $worker, 'the apply worker was restarted');
is(scalar_query(2, "SELECT last_value FROM fail_once"), '2',
    'the replica trigger fired twice: the transaction was attempted twice');
ok(wait_for_log(2, qr/cleared transient exception state after provider connection loss/, $off),
    'the connection-loss path cleared the transient exception state');
unlike(log_since(2, $off), qr/Transaction failed, subscription will be disabled/,
    'the retransmission did not enter sub_disable exception replay');
is(scalar_query(2, "SELECT count(*) FROM spock.exception_log WHERE table_name = 'retransmit'"),
   '0', 'nothing was logged for the retransmitted transaction');

destroy_cluster('teardown');
done_testing();
