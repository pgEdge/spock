use strict;
use warnings;
use Test::More;
use Time::HiRes qw(time);
use lib '.';
use lib 't';
use SpockTest qw(
    create_cluster destroy_cluster get_test_config
    psql_or_bail scalar_query wait_for_sub_status
    poll_query_until sync_nodes log_offset log_since
    wait_for_log
);

# =============================================================================
# Test: 163_pause_skips_initial_sync.pl
#
# An initial sync pauses the apply workers of its provider.  A worker of the
# provider that runs its own initial sync cannot pause, and is not waited for.
# Two nodes that subscribe to each other at the same moment used to wait for
# each other until spock.pause_timeout.
#
# 1. n1 copies from n3 and is held before its copied rows are committed.  n2
#    then copies from n1.  It must not wait for n1's worker.
#
# 2. n1's replication origin for n3 already names the position of its slot,
#    but the rows up to there are not in what n2 copied.  n2 must not take
#    that position over, or its own subscription to n3 skips those rows.
#
# 3. A worker that finishes its initial sync while the apply workers are
#    paused must pause before it applies anything.
#
# 4. Once the copied rows of n1 are committed, n2 must take the position over
#    even if n1 still builds indexes, or it applies those rows a second time.
#    A role that may not read the sync status of n1 fails the sync.
# =============================================================================

create_cluster(3, 'Create 3-node Spock cluster');

my $config      = get_test_config();
my $host        = $config->{host};
my $dbname      = $config->{db_name};
my $db_user     = $config->{db_user};
my $db_password = $config->{db_password};
my $pg_bin      = $config->{pg_bin};
my @port        = @{$config->{node_ports}};
my $repsets     = "ARRAY['default', 'default_insert_only', 'ddl_sql']";

sub dsn {
    my ($node) = @_;
    return "host=$host dbname=$dbname port=$port[$node - 1] " .
           "user=$db_user password=$db_password";
}

# Hold a lock on n1 in a psql session of its own; closing it lets go.
sub lock_on_n1 {
    my ($table, $mode, $pg_mode) = @_;
    open(my $fh, '|-', "$pg_bin/psql", '-X', '-q', '-h', $host,
        '-p', $port[0], '-U', $db_user, '-d', $dbname, '-o', '/dev/null')
        or die "cannot start psql on n1: $!";
    $fh->autoflush(1);
    print $fh "BEGIN;\nLOCK TABLE $table IN $mode MODE;\n";
    ok(poll_query_until(1,
        "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE relation = " .
        "'$table'::regclass AND mode = '$pg_mode' AND granted)", 't', 30),
        "$table is locked on n1");
    return $fh;
}

sub waits_for {
    my ($table) = @_;
    return poll_query_until(1,
        "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE relation = " .
        "'$table'::regclass AND NOT granted)", 't', 60);
}

psql_or_bail($_, "CREATE TABLE load (id int PRIMARY KEY, src text)") for 1 .. 3;

# n2's subscription to n3 is created disabled, with its slot made on n3 now,
# as add_node does, so n3 keeps every change from here on for n2.
psql_or_bail(2, "SELECT spock.sub_create('sub_n2_n3', '" . dsn(3) . "', " .
    "$repsets, false, false, '{}', '0', false, false)");
my $slot_n3 = scalar_query(2,
    "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n2_n3'");
psql_or_bail(3,
    "SELECT pg_create_logical_replication_slot('$slot_n3', 'spock_output')");
psql_or_bail(3, "INSERT INTO load SELECT g, 'n3' FROM generate_series(1, 3) g");

# ---------- 1. n2 syncs from n1 while n1 syncs from n3 ----------

# SHARE blocks the COPY into the table on n1, not the COPY out of it.
my $lock = lock_on_n1('load', 'SHARE', 'ShareLock');
psql_or_bail(1, "SELECT spock.sub_create('sub_n1_n3', '" . dsn(3) . "', " .
    "$repsets, false, true)");
ok(waits_for('load'), 'the copy from n3 to n1 is held');
is(scalar_query(1,
    "SELECT remote_lsn > '0/0' FROM pg_replication_origin_status s " .
    "JOIN spock.subscription ON sub_slot_name = s.external_id " .
    "WHERE sub_name = 'sub_n1_n3'"), 't',
    "n1's origin for n3 is already set");

my $log = log_offset(2);
psql_or_bail(2, "SELECT spock.sub_create('sub_n2_n1', '" . dsn(1) . "', " .
    "$repsets, false, true)");
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 60),
    'n2 replicates from n1');
unlike(log_since(2, $log), qr/could not pause apply workers on origin/,
    "n2's sync did not wait for n1's");
is(scalar_query(1, "SELECT sync_status <> 'r' FROM spock.local_sync_status " .
    "JOIN spock.subscription ON sub_id = sync_subid " .
    "WHERE sub_name = 'sub_n1_n3' AND sync_relname IS NULL"), 't',
    'n1 is still in its initial sync');
is(scalar_query(2, "SELECT count(*) FROM load"), '0',
    'n2 copied none of the rows from n3');

# ---------- 2. n2 resumes from n3 without a gap ----------

my $seed = scalar_query(2,
    "SELECT p.remote_commit_lsn FROM spock.progress p " .
    "JOIN spock.node n ON n.node_id = p.remote_node_id " .
    "WHERE n.node_name = 'n3'");
is(scalar_query(2, "SELECT '$seed'::pg_lsn = '0/0'::pg_lsn"), 't',
    "n2 did not take over n1's position for n3 ($seed)");

print $lock "COMMIT;\n";
close($lock);
ok(wait_for_sub_status(1, 'sub_n1_n3', 'replicating', 60),
    'n1 replicates from n3');
is(scalar_query(1, "SELECT count(*) FROM load"), '3', 'n1 has the rows of n3');

psql_or_bail(2, "SELECT pg_replication_origin_advance('$slot_n3', '$seed')");
psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n3')");
ok(wait_for_sub_status(2, 'sub_n2_n3', 'replicating', 60),
    'n2 replicates from n3');
ok(sync_nodes(3, 2, 'n3', 60), 'n2 has applied everything from n3');
is(scalar_query(2, "SELECT count(*) FROM load WHERE src = 'n3'"), '3',
    'n2 has the rows of n3');

# ---------- 3. a sync that ends during a pause ----------

psql_or_bail(1, "ALTER SYSTEM SET spock.pause_timeout = 60");
psql_or_bail(1, "SELECT pg_reload_conf()");

# The sync needs pg_replication_origin right after it made its slot.
$lock = lock_on_n1('pg_replication_origin', 'ACCESS EXCLUSIVE',
    'AccessExclusiveLock');
psql_or_bail(1, "SELECT spock.sub_create('sub_n1_n2', '" . dsn(2) . "', " .
    "$repsets, false, false)");
ok(waits_for('pg_replication_origin'), 'the sync from n2 to n1 is held');

my $start = time();
psql_or_bail(1, "SELECT spock.pause_apply_workers()");
cmp_ok(time() - $start, '<', 30, 'the pause does not wait for the sync');

print $lock "COMMIT;\n";
close($lock);
ok(poll_query_until(1,
    "SELECT sync_status FROM spock.local_sync_status " .
    "JOIN spock.subscription ON sub_id = sync_subid " .
    "WHERE sub_name = 'sub_n1_n2' AND sync_relname IS NULL", 'r', 30),
    'the sync from n2 to n1 ends during the pause');

my $slot_n2 = scalar_query(1,
    "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n1_n2'");
ok(poll_query_until(2,
    "SELECT active FROM pg_replication_slots WHERE slot_name = '$slot_n2'",
    't', 30), 'n2 sends to n1');
ok(poll_query_until(1, "SELECT paused FROM spock.worker_status " .
    "WHERE subscription_name = 'sub_n1_n2' AND worker_type = 'apply'",
    't', 30), 'the worker of n1 pauses');
psql_or_bail(2, "INSERT INTO load VALUES (100, 'n2')");
my $row_lsn = scalar_query(2, "SELECT pg_current_wal_lsn()");
ok(poll_query_until(2, "SELECT sent_lsn >= '$row_lsn'::pg_lsn " .
    "FROM pg_stat_replication JOIN pg_replication_slots ON active_pid = pid " .
    "WHERE slot_name = '$slot_n2'", 't', 30), 'n2 has sent the row to n1');
is(scalar_query(1, "SELECT count(*) FROM load WHERE id = 100"), '0',
    'the worker does not apply during the pause');
psql_or_bail(1, "SELECT spock.resume_apply_workers()");
ok(poll_query_until(1, "SELECT count(*) FROM load WHERE id = 100", '1', 30),
    'the worker applies after the pause');

# ---------- 4. a provider whose copy is done but not its indexes ----------

psql_or_bail(1, "SELECT spock.sub_drop('sub_n1_n2')");
psql_or_bail(1, "SELECT spock.sub_drop('sub_n1_n3')");
psql_or_bail(2, "SELECT spock.sub_drop('sub_n2_n1')");
psql_or_bail(2, "SELECT spock.sub_drop('sub_n2_n3')");
psql_or_bail($_, "DROP TABLE load") for 1 .. 3;

# n1 gets its tables from n3 this time.  Its sync must be held where it has no
# open transaction, since that would hold up the slot of n2 as well.  The check
# on held_a waits for an advisory lock, which stops the copy.  That gives the
# time to lock held_b, so that the build of its index has to wait.
psql_or_bail($_, "CREATE TABLE nokey (id int)") for 2, 3;
psql_or_bail(3, "CREATE FUNCTION hold(int) RETURNS bool IMMUTABLE " .
    "LANGUAGE plpgsql AS 'BEGIN PERFORM " .
    "pg_catalog.pg_advisory_xact_lock_shared(42); RETURN true; END'");
psql_or_bail(2, "CREATE TABLE held_a (id int)");
psql_or_bail(3, "CREATE TABLE held_a (id int CHECK (hold(id)))");
psql_or_bail($_, "CREATE TABLE held_b (id int)") for 2, 3;
psql_or_bail(3, "INSERT INTO held_a VALUES (1)");
psql_or_bail(3, "CREATE INDEX held_b_idx ON held_b (id)");

psql_or_bail(2, "SELECT spock.sub_create('sub2_n2_n3', '" . dsn(3) . "', " .
    "$repsets, false, false, '{}', '0', false, false)");
$slot_n3 = scalar_query(2,
    "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub2_n2_n3'");
psql_or_bail(3,
    "SELECT pg_create_logical_replication_slot('$slot_n3', 'spock_output')");
psql_or_bail(3, "INSERT INTO nokey SELECT generate_series(1, 3)");

open(my $advisory, '|-', "$pg_bin/psql", '-X', '-q', '-h', $host, '-p', $port[0],
    '-U', $db_user, '-d', $dbname, '-o', '/dev/null')
    or die "cannot start psql on n1: $!";
$advisory->autoflush(1);
print $advisory "BEGIN;\nSELECT pg_advisory_xact_lock(42);\n";
ok(poll_query_until(1, "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE " .
    "locktype = 'advisory' AND objid = 42 AND granted)", 't', 30),
    'the advisory lock is held on n1');

psql_or_bail(1, "SELECT spock.sub_create('sub2_n1_n3', '" . dsn(3) . "', " .
    "$repsets, true, true)");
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

# n2 connects to n1 as a role that may not read the sync status yet.  Its sync
# must fail rather than go on without the positions of n1.
psql_or_bail(1, "CREATE ROLE syncer LOGIN REPLICATION PASSWORD '$db_password'");
psql_or_bail(1, "GRANT USAGE ON SCHEMA spock TO syncer");
psql_or_bail(1, "GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA spock TO syncer");
psql_or_bail(1, "GRANT SELECT ON ALL TABLES IN SCHEMA spock, public TO syncer");
psql_or_bail(1, "GRANT SELECT ON pg_replication_origin, " .
    "pg_replication_origin_status TO syncer");
psql_or_bail(1, "GRANT EXECUTE ON FUNCTION " .
    "pg_show_replication_origin_status() TO syncer");
psql_or_bail(1, "REVOKE SELECT ON spock.local_sync_status FROM syncer");

$log = log_offset(2);
psql_or_bail(2, "SELECT spock.sub_create('sub2_n2_n1', 'host=$host " .
    "dbname=$dbname port=$port[0] user=syncer password=$db_password', " .
    "$repsets, false, true)");
ok(wait_for_log(2, qr/ERROR: .*permission denied for table local_sync_status/,
    $log, 60), 'the sync of n2 fails without the privilege');
is(scalar_query(2, "SELECT sync_status FROM spock.local_sync_status " .
    "JOIN spock.subscription ON sub_id = sync_subid " .
    "WHERE sub_name = 'sub2_n2_n1' AND sync_relname IS NULL"), 'i',
    'the sync of n2 has not copied anything');
# No apply worker of n1 is running that could end the pause by its timeout.
ok(poll_query_until(1, "SELECT apply_paused FROM spock.get_monitor_summary()",
    'f', 30), 'the failed sync ends its pause');

psql_or_bail(1, "GRANT SELECT ON spock.local_sync_status TO syncer");
ok(wait_for_sub_status(2, 'sub2_n2_n1', 'replicating', 60),
    'n2 replicates from n1 with the privilege');
is(scalar_query(1, "SELECT sync_status FROM spock.local_sync_status " .
    "JOIN spock.subscription ON sub_id = sync_subid " .
    "WHERE sub_name = 'sub2_n1_n3' AND sync_relname IS NULL"), 'c',
    'n1 is still not ready');
is(scalar_query(2, "SELECT count(*) FROM nokey"), '3',
    'n2 copied the rows from n3');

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

destroy_cluster('Destroy test cluster');
done_testing();
