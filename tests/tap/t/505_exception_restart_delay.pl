#!/usr/bin/env perl
#
# 505_exception_restart_delay.pl - restart pacing of the apply worker around exceptions
#
# tier: pr
#
# The manager restarts an apply worker that exited with an error
# restart_delay milliseconds after it exited.  spock.restart_delay_default
# applies to a freshly registered worker and to one retrying an exception
# replay; spock.restart_delay_on_exception replaces it as soon as the worker
# receives a BEGIN, and a completed discard resets it to 0 until the next
# BEGIN.  A worker that is terminated detaches cleanly and is restarted
# without any failure recorded.  The test reads
# spock.worker_status.restart_delay at each of these points with the two
# GUCs set apart (default 2000 ms, on_exception 4000 ms), then makes an exception replay itself fail (a unique index on
# spock.exception_log rejects the second row of a transdiscard replay): the
# worker exits and is restarted every restart_delay_default (the replayed
# BEGIN re-enters exception handling, which installs that delay), the
# replacements fail the same way, get_pending_exceptions() reports the stuck
# transaction throughout, and dropping the index lets the replay complete.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(
    create_cluster destroy_cluster psql psql_or_bail scalar_query set_guc
    sub_create sync_nodes wait_for_exception_log wait_for_sub_status
    apply_worker_pid poll_query_until log_offset wait_for_log log_matches
);

create_cluster(2, 'two-node cluster',
    extra_conf => "spock.restart_delay_default = 2000\n" .
                  "spock.restart_delay_on_exception = 4000\n");

psql_or_bail(1, q{
    SET spock.enable_ddl_replication = off;
    CREATE TABLE paced (id int PRIMARY KEY, name text UNIQUE);
    SELECT spock.repset_add_table('default', 'paced');
});
psql_or_bail(2, "CREATE TABLE paced (id int PRIMARY KEY, name text UNIQUE)");
set_guc(2, 'spock.exception_behaviour', 'transdiscard');
set_guc(2, 'spock.exception_logging', 'all');

my $status = "FROM spock.worker_status WHERE subscription_name = 'sub_n1_n2'";

sub restart_delay {
    return scalar_query(2, "SELECT restart_delay $status");
}

note('restart_delay of the worker at each stage');
is(scalar_query(2, "SHOW spock.restart_delay_default"), '2s', 'restart_delay_default is 2000 ms');
is(scalar_query(2, "SHOW spock.restart_delay_on_exception"), '4s', 'restart_delay_on_exception is 4000 ms');
sub_create(2, 'sub_n1_n2', 1, sync_structure => 0, sync_data => 0);
is(restart_delay(), '2000', 'a worker that has not received a BEGIN carries restart_delay_default');
psql_or_bail(1, "INSERT INTO paced VALUES (1, 'one')");
ok(sync_nodes(1, 2), 'a transaction replicates');
is(restart_delay(), '4000', 'after a BEGIN the worker carries restart_delay_on_exception');

psql_or_bail(2, "INSERT INTO paced VALUES (100, 'clash')");
psql_or_bail(1, "INSERT INTO paced VALUES (2, 'clash')");
ok(wait_for_exception_log(2, "table_name = 'paced'"), 'a failing transaction is discarded');
ok(sync_nodes(1, 2), 'replication continues after the discard');
is(restart_delay(), '0', 'a completed discard resets restart_delay to 0');
psql_or_bail(1, "INSERT INTO paced VALUES (3, 'three')");
ok(sync_nodes(1, 2), 'the next transaction replicates');
is(restart_delay(), '4000', 'the next BEGIN restores restart_delay_on_exception');
is(scalar_query(2, "SELECT count(*) FROM spock.get_pending_exceptions()"), '0',
    'no exception is pending after the discard');

note('a terminated worker detaches cleanly and is restarted without a recorded failure');
my $old = apply_worker_pid(2, 'sub_n1_n2');
my $off = log_offset(2);
psql_or_bail(2, "SELECT pg_terminate_backend($old)");
ok(wait_for_log(2, qr/apply worker \[$old\] at slot \d+ generation \d+ detaching cleanly/, $off),
    'the terminated worker detaches cleanly');
ok(poll_query_until(2, "SELECT pid IS NOT NULL AND pid <> $old AND terminated_at IS NULL $status", 't', 15),
    'a replacement worker runs with no termination recorded');
is(restart_delay(), '2000', 'the replacement starts with restart_delay_default again');
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating'), 'subscription replicates after the restart');
psql_or_bail(1, "INSERT INTO paced VALUES (4, 'four')");
ok(sync_nodes(1, 2), 'replication continues with the replacement');

note('a replay that fails is retried with restart_delay_default pacing');
# A unique index on remote_xid makes the second exception_log row of a
# replayed two-row transaction fail; the replay errors out, the worker
# exits, and the retransmitted transaction enters exception handling again
# in the replacement, which fails the same way.  Each replacement lives for
# milliseconds, so the restart gaps are read from spock.events rather than
# from a poll.
psql_or_bail(2, "TRUNCATE spock.exception_log");
psql_or_bail(2, "SET spock.enable_ddl_replication = off; " .
                "CREATE UNIQUE INDEX exception_log_xid ON spock.exception_log (remote_xid)");
psql_or_bail(2, "INSERT INTO paced VALUES (101, 'clash2')");
$off = log_offset(2);
my ($rc, $t0) = psql(2, "SELECT now()");
psql_or_bail(1, "INSERT INTO paced VALUES (5, 'five'), (6, 'clash2')");
ok(wait_for_log(2, qr/error during exception handling: .*duplicate key value violates unique constraint "exception_log_xid"/, $off),
    'the replay fails on the exception_log index');
ok(wait_for_log(2, qr/apply worker \[\d+\] at slot \d+ generation \d+ exiting with error/, $off),
    'the worker exits with an error');
ok(poll_query_until(2, "SELECT pid IS NULL AND terminated_at IS NOT NULL AND restart_delay = 2000 $status"),
    'worker_status shows the exited worker waiting with restart_delay_default');
ok(poll_query_until(2,
       "SELECT count(*) = 1 FROM spock.get_pending_exceptions() " .
       "WHERE subscription_name = 'sub_n1_n2' AND commit_lsn IS NOT NULL " .
       "AND failed_action_number = 3 AND error_message LIKE '[SQLSTATE 23505]%'"),
   'get_pending_exceptions() reports the transaction, its failing action and the error');
ok(wait_for_log(2, qr/entering exception handling/, $off),
    'the replacement enters exception handling for the retransmitted transaction');
my $events = "FROM spock.events WHERE subscription_name = 'sub_n1_n2' AND event_time > '$t0'";
ok(poll_query_until(2, "SELECT count(*) >= 3 $events AND event_type = 'worker_failed'", 't', 30),
    'the replacement fails the replay again and is restarted again');
# Gap between each worker_failed event and the worker_started that follows.
my $gaps = "SELECT extract(epoch FROM event_time - lag(event_time) OVER (ORDER BY event_time)) AS gap, " .
           "event_type $events AND event_type IN ('worker_failed', 'worker_started')";
my ($min_gap, $max_gap) = split /\|/, scalar_query(2,
    "SELECT round(min(gap)::numeric, 2) || '|' || round(max(gap)::numeric, 2) " .
    "FROM ($gaps) g WHERE event_type = 'worker_started'");
cmp_ok($min_gap, '>=', 1.9, "no replacement started sooner than restart_delay_default after an exit (min gap $min_gap s)");
cmp_ok($max_gap, '<', 3.9, "and none waited as long as restart_delay_on_exception (max gap $max_gap s)");
cmp_ok(log_matches(2, qr/error during exception handling/, $off), '>=', 2,
    'the server log shows the repeated replay failures');
is(scalar_query(2, "SELECT count(*) FROM spock.get_pending_exceptions()"), '1',
    'the exception stays pending across the restarts');
is(scalar_query(2, "SELECT count(*) FROM paced WHERE id IN (5, 6)"), '0',
    'nothing of the transaction is applied while the replay fails');
is(scalar_query(2, "SELECT sub_enabled FROM spock.subscription WHERE sub_name = 'sub_n1_n2'"),
   't', 'the subscription stays enabled');

note('the replay completes once its cause is removed');
psql_or_bail(2, "SET spock.enable_ddl_replication = off; DROP INDEX spock.exception_log_xid");
ok(wait_for_log(2, qr/Transaction discarded in TRANSDISCARD mode/, $off, 60),
    'the next replay discards the transaction');
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 60), 'subscription replicates again');
ok(poll_query_until(2, "SELECT count(*) = 0 FROM spock.get_pending_exceptions()"),
    'no exception is pending any more');
is(scalar_query(2,
       "SELECT string_agg(e->>'value', ',' ORDER BY command_counter) FROM spock.exception_log, " .
       "jsonb_array_elements(remote_new_tup) e WHERE e->>'attname' = 'id'"),
   '5,6', 'both rows of the discarded transaction are logged');
psql_or_bail(1, "INSERT INTO paced VALUES (7, 'seven')");
ok(sync_nodes(1, 2, undef, 60), 'replication continues');
is(scalar_query(2, "SELECT count(*) FROM paced WHERE id = 7"), '1', 'the next transaction is applied');
is(restart_delay(), '4000', 'the worker carries restart_delay_on_exception again');

destroy_cluster('teardown');
done_testing();
