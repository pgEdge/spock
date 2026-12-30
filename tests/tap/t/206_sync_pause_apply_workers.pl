#!/usr/bin/env perl
#
# 206_sync_pause_apply_workers.pl - pausing and resuming apply workers around a sync
#
# tier: daily
#
# spock.pause_apply_workers() makes every apply worker of the database stop
# between transactions and waits until all of them have, for at most
# spock.pause_timeout; spock.resume_apply_workers() lets them go on, and a
# worker whose pause runs out goes on by itself.  An initial sync pauses
# the provider's workers this way while it creates its slot and reads the
# provider's progress.  The test drives a three-node cluster from the
# plain calls (idle workers pause at once, nothing is applied until the
# resume, the pause times out, a plain role may not call them) through
# workers held in a transaction (a pause that times out or is cancelled
# must let the workers that did pause go on at once; a pause that another
# session ends must fail; when nobody resumes, the first worker to time
# out wakes the others) to syncs that run into each other: a worker of the
# provider that is in its own initial sync is not waited for and its
# position for a third node is taken over only once its copied rows are
# committed, a sync that ends during a pause pauses before it applies, and
# a role that may not read the provider's sync status fails the sync
# instead of going on without the provider's positions.

use strict;
use warnings;
use lib 't';
use Test::More;
use Time::HiRes qw(time);
use SpockTest qw(create_cluster destroy_cluster sub_create sub_drop
                 psql psql_or_bail psql_ok psql_fails scalar_query
                 wait_for_sub_status poll_query_until sync_nodes
                 log_offset log_since wait_for_log set_guc node_conninfo
                 psql_background psql_background_wait psql_session);

create_cluster(3, 'three-node cluster');

my $timeout = 10;
my $repsets = ['default', 'default_insert_only', 'ddl_sql'];
set_guc(1, 'spock.pause_timeout', $timeout);

# Run spock.pause_apply_workers() on n1 in the background; finish_pause()
# waits for it and returns what it wrote to stderr.
sub start_pause {
    my $h = psql_background(1, 'SELECT spock.pause_apply_workers()');
    ok(poll_query_until(1,
        "SELECT count(*) FROM pg_stat_activity WHERE state = 'active' " .
        "AND query = 'SELECT spock.pause_apply_workers()'", '1'),
        'the pause waits for the workers');
    return $h;
}

sub finish_pause {
    my ($h) = @_;
    my ($rc, $out, $err) = psql_background_wait($h);
    return $err;
}

# Hold a lock on n1 in a session of its own; the returned handle takes
# COMMIT to let go.
sub lock_on_n1 {
    my ($table, $mode, $pg_mode) = @_;
    my $s = psql_session(1);
    print $s "BEGIN;\nLOCK TABLE $table IN $mode MODE;\n";
    ok(poll_query_until(1,
        "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE relation = " .
        "'$table'::regclass AND mode = '$pg_mode' AND granted)"),
        "$table is locked on n1");
    return $s;
}

sub waits_for {
    my ($table) = @_;
    return poll_query_until(1,
        "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE relation = " .
        "'$table'::regclass AND NOT granted)", 't', 60);
}

# n1 applies from n2 and from n3.
for my $n (2, 3) {
    sub_create(1, "sub_n1_n$n", $n, sync_structure => 0, sync_data => 0, timeout => 60);
    psql_or_bail($n, "CREATE TABLE from_n$n (id int PRIMARY KEY)");
    ok(sync_nodes($n, 1), "n1 has the table from n$n");
}

# ---------------------------------------------------------------------------
note('pause and resume with idle workers');
# ---------------------------------------------------------------------------

my $start = time();
psql_ok(1, "SELECT spock.pause_apply_workers()", 'idle workers pause');
cmp_ok(time() - $start, '<', $timeout, 'the pause did not wait for its timeout');
is(scalar_query(1, "SELECT count(*) FROM spock.worker_status " .
                   "WHERE worker_type = 'apply' AND paused"), '2',
   'both apply workers report themselves paused');
is(scalar_query(1, "SELECT apply_paused FROM spock.get_monitor_summary()"), 't',
   'the monitor summary reports the pause');
psql_or_bail(2, "INSERT INTO from_n2 VALUES (1)");
ok(!sync_nodes(2, 1, 'n2', 3), 'nothing from n2 is applied during the pause');
is(scalar_query(1, "SELECT count(*) FROM from_n2"), '0',
   'the row written during the pause is not on n1');
psql_ok(1, "SELECT spock.resume_apply_workers()", 'the workers are resumed');
ok(sync_nodes(2, 1), 'n1 applies from n2 after the resume');
is(scalar_query(1, "SELECT count(*) FROM from_n2"), '1',
   'the row written during the pause is applied after it');
is(scalar_query(1, "SELECT count(*) FROM spock.worker_status " .
                   "WHERE worker_type = 'apply' AND paused"), '0',
   'no worker reports itself paused after the resume');
psql_ok(1, "SELECT spock.resume_apply_workers()",
        'a resume without a pause is accepted');

psql_or_bail(1, "CREATE ROLE plain LOGIN; GRANT USAGE ON SCHEMA spock TO plain");
for my $call (qw(pause resume)) {
    my ($rc, $out, $err) = psql(1, "SELECT spock.${call}_apply_workers()", user => 'plain');
    isnt($rc, 0, "a plain role may not call ${call}_apply_workers()");
    like($err, qr/permission denied for function ${call}_apply_workers/,
         "the plain role is refused with permission denied");
}

# ---------------------------------------------------------------------------
note('spock.pause_timeout when nobody resumes');
# ---------------------------------------------------------------------------

my $log = log_offset(1);
psql_ok(1, "SELECT spock.pause_apply_workers()", 'the workers pause');
psql_or_bail(2, "INSERT INTO from_n2 VALUES (2)");
ok(wait_for_log(1, qr/apply worker pause timed out/, $log, $timeout + 30),
   'a worker gives up its pause after spock.pause_timeout');
ok(poll_query_until(1, "SELECT count(*) FROM from_n2", '2'),
   'the worker applies after its pause ran out');
psql_or_bail(1, "SELECT spock.resume_apply_workers()");

# ---------------------------------------------------------------------------
note('block both workers in a transaction');
# ---------------------------------------------------------------------------

my %lock;
for my $n (2, 3) {
    $lock{$n} = lock_on_n1("from_n$n", 'ACCESS EXCLUSIVE', 'AccessExclusiveLock');
    psql_or_bail($n, "INSERT INTO from_n$n VALUES (10)");
    ok(waits_for("from_n$n"), "the worker for n$n is blocked in a transaction");
}

# ---------------------------------------------------------------------------
note('one worker pauses late, the other never');
# ---------------------------------------------------------------------------

$log = log_offset(1);
$start = time();
my $pauser = start_pause();
# The pause has to run for a while before the worker for n2 pauses, so that
# its own timeout starts well after the call's; there is nothing to poll for.
sleep(4);
print { $lock{2} } "COMMIT;\n";
close($lock{2});
ok(poll_query_until(1, "SELECT count(*) FROM from_n2 WHERE id = 10", '1', 5),
   'the worker for n2 finished its transaction');
psql_or_bail(2, "INSERT INTO from_n2 VALUES (11)");
ok(!sync_nodes(2, 1, 'n2', 2), 'the worker for n2 is paused');

my $message = finish_pause($pauser);
my $gave_up = time() - $start;
like($message, qr/timed out waiting for apply workers to pause/, 'the pause timed out');
cmp_ok($gave_up, '>=', $timeout, 'the pause waited for its timeout');

# ---------------------------------------------------------------------------
note('the paused worker goes on at once, also after a cancel');
# ---------------------------------------------------------------------------

ok(poll_query_until(1, "SELECT count(*) FROM from_n2 WHERE id = 11", '1'),
   'the worker for n2 applied what n2 wrote during the pause');
unlike(log_since(1, $log), qr/apply worker pause timed out/,
       'no worker slept until its own timeout');

# The worker for n2 is idle now and pauses at once.  A call that is
# cancelled must let it go on as well.
$log = log_offset(1);
psql(1, "SET statement_timeout = '3s'; SELECT spock.pause_apply_workers()");
ok(wait_for_log(1, qr/canceling statement due to statement timeout/, $log),
   'a pause was cancelled');
psql_or_bail(2, "INSERT INTO from_n2 VALUES (12)");
ok(poll_query_until(1, "SELECT count(*) FROM from_n2 WHERE id = 12", '1'),
   'the worker for n2 applies after the cancelled pause');
unlike(log_since(1, $log), qr/apply worker pause timed out/,
       'no worker slept until its own timeout after the cancel');

# ---------------------------------------------------------------------------
note('a pause that another session ends');
# ---------------------------------------------------------------------------

# The worker for n3 is still blocked, so the call waits until the other
# session resumes the workers.
$start = time();
$pauser = start_pause();
# Give the call a moment to be waiting before it is ended.
sleep(1);
psql_or_bail(1, "SELECT spock.resume_apply_workers()");
like(finish_pause($pauser), qr/the pause ended before all apply workers had paused/,
     'the call fails when another session ends its pause');
cmp_ok(time() - $start, '<', $timeout, 'it did not wait for its timeout');

# The other session can also start a pause of its own right away.  The
# first call must fail and leave that pause alone.
$start = time();
$pauser = start_pause();
# As above, let the call wait a moment before its pause is replaced.
sleep(1);
my $other = psql_session(1);
print $other "SELECT spock.resume_apply_workers(), spock.pause_apply_workers();\n";
like(finish_pause($pauser), qr/the pause ended before all apply workers had paused/,
     'the call fails when another session replaces its pause');
cmp_ok(time() - $start, '<', $timeout / 2, 'it noticed that at once');
ok(poll_query_until(1,
    "SELECT count(*) FROM pg_stat_activity WHERE state = 'active' " .
    "AND query LIKE 'SELECT spock.resume_apply_workers(), %'", '1'),
   'the pause of the other session goes on');
psql_or_bail(1, "SELECT spock.resume_apply_workers()");
close($other);

print { $lock{3} } "COMMIT;\n";
close($lock{3});
ok(poll_query_until(1, "SELECT count(*) FROM from_n3", '1'),
   'the worker for n3 applied its transaction');

# ---------------------------------------------------------------------------
note('a pause that nobody ends with two workers');
# ---------------------------------------------------------------------------

# The worker for n3 pauses at once, the one for n2 four seconds later.  The
# call succeeds, but nobody resumes the workers.  The worker for n3 times
# out first and must wake the one for n2.
$lock{2} = lock_on_n1('from_n2', 'ACCESS EXCLUSIVE', 'AccessExclusiveLock');
psql_or_bail(2, "INSERT INTO from_n2 VALUES (13)");
ok(waits_for('from_n2'), 'the worker for n2 is blocked in a transaction');

$log = log_offset(1);
$pauser = start_pause();
# As above: the second worker has to pause well after the first.
sleep(4);
print { $lock{2} } "COMMIT;\n";
close($lock{2});
is(finish_pause($pauser), '', 'the call paused both workers');
psql_or_bail(2, "INSERT INTO from_n2 VALUES (14)");
ok(poll_query_until(1, "SELECT count(*) FROM from_n2 WHERE id = 14", '1'),
   'the worker for n2 applies after the pause ran out');
ok(wait_for_log(1, qr/apply worker pause timed out/, $log),
   'a worker slept until its timeout');
is(scalar(() = log_since(1, $log) =~ /apply worker pause timed out/g), 1,
   'only the first worker slept until its timeout');

# ---------------------------------------------------------------------------
note('syncs that run into each other');
# ---------------------------------------------------------------------------

sub_drop(1, 'sub_n1_n2');
sub_drop(1, 'sub_n1_n3');
psql_or_bail($_, "SET spock.enable_ddl_replication = off; " .
                 "DROP TABLE IF EXISTS from_n2, from_n3 CASCADE") for 1 .. 3;
psql_or_bail($_, "CREATE TABLE load (id int PRIMARY KEY, src text)") for 1 .. 3;

# n2's subscription to n3 is created disabled, with its slot made on n3 now,
# as add_node does, so n3 keeps every change from here on for n2.
sub_create(2, 'sub_n2_n3', 3, sync_structure => 0, sync_data => 0, wait => 0,
           extra => "'{}', '0', false, false");
my $slot_n3 = scalar_query(2,
    "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n2_n3'");
psql_or_bail(3, "SELECT pg_create_logical_replication_slot('$slot_n3', 'spock_output')");
psql_or_bail(3, "INSERT INTO load SELECT g, 'n3' FROM generate_series(1, 3) g");

# ---- n2 syncs from n1 while n1 syncs from n3 ----

# SHARE blocks the COPY into the table on n1, not the COPY out of it.
my $lock = lock_on_n1('load', 'SHARE', 'ShareLock');
sub_create(1, 'sub_n1_n3', 3, sync_structure => 0, sync_data => 1, wait => 0);
ok(waits_for('load'), 'the copy from n3 to n1 is held');
is(scalar_query(1,
    "SELECT remote_lsn > '0/0' FROM pg_replication_origin_status s " .
    "JOIN spock.subscription ON sub_slot_name = s.external_id " .
    "WHERE sub_name = 'sub_n1_n3'"), 't',
    "n1's origin for n3 is already set");

$log = log_offset(2);
sub_create(2, 'sub_n2_n1', 1, sync_structure => 0, sync_data => 1, wait => 0);
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 60), 'n2 replicates from n1');
unlike(log_since(2, $log), qr/could not pause apply workers on origin/,
       "n2's sync did not wait for n1's");
is(scalar_query(1, "SELECT sync_status <> 'r' FROM spock.local_sync_status " .
    "JOIN spock.subscription ON sub_id = sync_subid " .
    "WHERE sub_name = 'sub_n1_n3' AND sync_relname IS NULL"), 't',
    'n1 is still in its initial sync');
is(scalar_query(2, "SELECT count(*) FROM load"), '0',
   'n2 copied none of the rows from n3');

# ---- n2 resumes from n3 without a gap ----

my $seed = scalar_query(2,
    "SELECT p.remote_commit_lsn FROM spock.progress p " .
    "JOIN spock.node n ON n.node_id = p.remote_node_id " .
    "WHERE n.node_name = 'n3'");
is(scalar_query(2, "SELECT '$seed'::pg_lsn = '0/0'::pg_lsn"), 't',
   "n2 did not take over n1's position for n3 ($seed)");

print $lock "COMMIT;\n";
close($lock);
ok(wait_for_sub_status(1, 'sub_n1_n3', 'replicating', 60), 'n1 replicates from n3');
is(scalar_query(1, "SELECT count(*) FROM load"), '3', 'n1 has the rows of n3');

psql_or_bail(2, "SELECT pg_replication_origin_advance('$slot_n3', '$seed')");
psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n3')");
ok(wait_for_sub_status(2, 'sub_n2_n3', 'replicating', 60), 'n2 replicates from n3');
ok(sync_nodes(3, 2, 'n3', 60), 'n2 has applied everything from n3');
is(scalar_query(2, "SELECT count(*) FROM load WHERE src = 'n3'"), '3',
   'n2 has the rows of n3');

# ---- a sync that ends during a pause ----

set_guc(1, 'spock.pause_timeout', 60);

# The sync needs pg_replication_origin right after it made its slot.
$lock = lock_on_n1('pg_replication_origin', 'ACCESS EXCLUSIVE', 'AccessExclusiveLock');
sub_create(1, 'sub_n1_n2', 2, sync_structure => 0, sync_data => 0, wait => 0);
ok(waits_for('pg_replication_origin'), 'the sync from n2 to n1 is held');

$start = time();
psql_or_bail(1, "SELECT spock.pause_apply_workers()");
cmp_ok(time() - $start, '<', 30, 'the pause does not wait for the sync');

print $lock "COMMIT;\n";
close($lock);
ok(poll_query_until(1,
    "SELECT sync_status FROM spock.local_sync_status " .
    "JOIN spock.subscription ON sub_id = sync_subid " .
    "WHERE sub_name = 'sub_n1_n2' AND sync_relname IS NULL", 'r'),
    'the sync from n2 to n1 ends during the pause');

my $slot_n2 = scalar_query(1,
    "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n1_n2'");
ok(poll_query_until(2,
    "SELECT active FROM pg_replication_slots WHERE slot_name = '$slot_n2'"),
   'n2 sends to n1');
ok(poll_query_until(1, "SELECT paused FROM spock.worker_status " .
    "WHERE subscription_name = 'sub_n1_n2' AND worker_type = 'apply'"),
   'the worker of n1 pauses');
psql_or_bail(2, "INSERT INTO load VALUES (100, 'n2')");
my $row_lsn = scalar_query(2, "SELECT pg_current_wal_lsn()");
ok(poll_query_until(2, "SELECT sent_lsn >= '$row_lsn'::pg_lsn " .
    "FROM pg_stat_replication JOIN pg_replication_slots ON active_pid = pid " .
    "WHERE slot_name = '$slot_n2'"), 'n2 has sent the row to n1');
is(scalar_query(1, "SELECT count(*) FROM load WHERE id = 100"), '0',
   'the worker does not apply during the pause');
psql_or_bail(1, "SELECT spock.resume_apply_workers()");
ok(poll_query_until(1, "SELECT count(*) FROM load WHERE id = 100", '1'),
   'the worker applies after the pause');

# ---- a provider whose copy is done but not its indexes ----

sub_drop(1, 'sub_n1_n2');
sub_drop(1, 'sub_n1_n3');
sub_drop(2, 'sub_n2_n1');
sub_drop(2, 'sub_n2_n3');
psql_or_bail($_, "DROP TABLE load") for 1 .. 3;

# n1 gets its tables from n3 this time.  Its sync must be held where it has
# no open transaction, since that would hold up the slot of n2 as well.  The
# check on held_a waits for an advisory lock, which stops the copy.  That
# gives the time to lock held_b, so that the build of its index has to wait.
psql_or_bail($_, "CREATE TABLE nokey (id int)") for 2, 3;
psql_or_bail(3, "CREATE FUNCTION hold(int) RETURNS bool IMMUTABLE " .
    "LANGUAGE plpgsql AS 'BEGIN PERFORM " .
    "pg_catalog.pg_advisory_xact_lock_shared(42); RETURN true; END'");
psql_or_bail(2, "CREATE TABLE held_a (id int)");
psql_or_bail(3, "CREATE TABLE held_a (id int CHECK (hold(id)))");
psql_or_bail($_, "CREATE TABLE held_b (id int)") for 2, 3;
psql_or_bail(3, "INSERT INTO held_a VALUES (1)");
psql_or_bail(3, "CREATE INDEX held_b_idx ON held_b (id)");

sub_create(2, 'sub2_n2_n3', 3, sync_structure => 0, sync_data => 0, wait => 0,
           extra => "'{}', '0', false, false");
$slot_n3 = scalar_query(2,
    "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub2_n2_n3'");
psql_or_bail(3, "SELECT pg_create_logical_replication_slot('$slot_n3', 'spock_output')");
psql_or_bail(3, "INSERT INTO nokey SELECT generate_series(1, 3)");

my $advisory = psql_session(1);
print $advisory "BEGIN;\nSELECT pg_advisory_xact_lock(42);\n";
ok(poll_query_until(1, "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE " .
    "locktype = 'advisory' AND objid = 42 AND granted)"),
   'the advisory lock is held on n1');

sub_create(1, 'sub2_n1_n3', 3, sync_structure => 1, sync_data => 1, wait => 0);
ok(poll_query_until(1, "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE " .
    "locktype = 'advisory' AND objid = 42 AND NOT granted)", 't', 60),
   'the copy from n3 to n1 is held again');
$lock = lock_on_n1('held_b', 'ROW EXCLUSIVE', 'RowExclusiveLock');
print $advisory "COMMIT;\n";
close($advisory);
ok(waits_for('held_b'), 'the index build on n1 is held');
is(scalar_query(1, "SELECT sync_status FROM spock.local_sync_status " .
    "JOIN spock.subscription ON sub_id = sync_subid " .
    "WHERE sub_name = 'sub2_n1_n3' AND sync_relname IS NULL"), 'c',
    'n1 has copied from n3 but is not ready');

psql_or_bail(1, "SELECT spock.repset_add_table('default_insert_only', 'nokey') " .
    "WHERE NOT EXISTS (SELECT 1 FROM spock.replication_set_table " .
    "WHERE set_reloid = 'nokey'::regclass)");

# n2 connects to n1 as a role that may not read the sync status yet.  Its
# sync must fail rather than go on without the positions of n1.
my $syncer_dsn = node_conninfo(1) =~ s/user=\S+/user=syncer/r;
psql_or_bail(1, "CREATE ROLE syncer LOGIN REPLICATION PASSWORD 'regression'");
psql_or_bail(1, "GRANT USAGE ON SCHEMA spock TO syncer");
psql_or_bail(1, "GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA spock TO syncer");
psql_or_bail(1, "GRANT SELECT ON ALL TABLES IN SCHEMA spock, public TO syncer");
psql_or_bail(1, "GRANT SELECT ON pg_replication_origin, pg_replication_origin_status TO syncer");
psql_or_bail(1, "GRANT EXECUTE ON FUNCTION pg_show_replication_origin_status() TO syncer");
psql_or_bail(1, "REVOKE SELECT ON spock.local_sync_status FROM syncer");

$log = log_offset(2);
psql_or_bail(2, "SELECT spock.sub_create('sub2_n2_n1', '$syncer_dsn', " .
    "ARRAY['default', 'default_insert_only', 'ddl_sql'], false, true)");
ok(wait_for_log(2, qr/ERROR: .*permission denied for table local_sync_status/, $log, 60),
   'the sync of n2 fails without the privilege');
is(scalar_query(2, "SELECT sync_status FROM spock.local_sync_status " .
    "JOIN spock.subscription ON sub_id = sync_subid " .
    "WHERE sub_name = 'sub2_n2_n1' AND sync_relname IS NULL"), 'i',
    'the sync of n2 has not copied anything');
# No apply worker of n1 is running that could end the pause by its timeout.
ok(poll_query_until(1, "SELECT apply_paused FROM spock.get_monitor_summary()", 'f'),
   'the failed sync ends its pause');

psql_or_bail(1, "GRANT SELECT ON spock.local_sync_status TO syncer");
ok(wait_for_sub_status(2, 'sub2_n2_n1', 'replicating', 60),
   'n2 replicates from n1 with the privilege');
is(scalar_query(1, "SELECT sync_status FROM spock.local_sync_status " .
    "JOIN spock.subscription ON sub_id = sync_subid " .
    "WHERE sub_name = 'sub2_n1_n3' AND sync_relname IS NULL"), 'c',
    'n1 is still not ready');
is(scalar_query(2, "SELECT count(*) FROM nokey"), '3', 'n2 copied the rows from n3');

# n2 has these rows, and without a key it would insert them again.
$seed = scalar_query(2,
    "SELECT p.remote_commit_lsn FROM spock.progress p " .
    "JOIN spock.node n ON n.node_id = p.remote_node_id " .
    "WHERE n.node_name = 'n3'");
is(scalar_query(1, "SELECT remote_lsn = '$seed'::pg_lsn " .
    "FROM pg_replication_origin_status s " .
    "JOIN spock.subscription ON sub_slot_name = s.external_id " .
    "WHERE sub_name = 'sub2_n1_n3'"), 't',
    "n2 took over n1's position for n3 ($seed)");
psql_or_bail(2, "SELECT pg_replication_origin_advance('$slot_n3', '$seed')");
psql_or_bail(2, "SELECT spock.sub_enable('sub2_n2_n3')");
psql_or_bail(3, "INSERT INTO nokey VALUES (4)");
ok(sync_nodes(3, 2, 'n3', 60), 'n2 has applied everything from n3');
is(scalar_query(2, "SELECT string_agg(id::text, ',' ORDER BY id) FROM nokey"),
   '1,2,3,4', 'n2 has each row of n3 once');

print $lock "COMMIT;\n";
close($lock);
ok(wait_for_sub_status(1, 'sub2_n1_n3', 'replicating', 60),
   'n1 replicates from n3 again');

destroy_cluster('teardown');
done_testing();
