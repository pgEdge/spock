#!/usr/bin/env perl
#
# 012_core_progress_tracking.pl - the spock.progress record of applied commits
#
# tier: pr
#
# spock.progress keeps, per (receiver, origin), the LSN and commit timestamp
# of the last transaction applied from that origin and the timestamp of
# the one before it.  It lives in shared memory, is recovered from the
# commit timestamps of applied transactions after a crash, and the apply
# worker maintains it without any WAL flush of its own: before the WAL
# resource manager was removed every applied commit issued a second
# XLogFlush for it, doubling fsync pressure on the apply path.
#
# The test drives three nodes and asserts, in that order: the row a
# subscription creates and how it follows the provider's commits; that N
# small applied commits cost far fewer than N WAL fsyncs on the
# subscriber; that catching up with a pgbench backlog leaves the data and
# the progress row consistent with the provider; that when n1 forwards an
# older commit from n2 to n3 after a newer commit of its own, n3's LSN
# follows stream order while prev_remote_ts records the older timestamp;
# and that crash recovery leaves prev_remote_ts unset rather than
# inventing a value.
#
# The pgbench part is tunable with PGBENCH_SCALE, PGBENCH_CLIENTS,
# PGBENCH_JOBS and PGBENCH_TIME; the defaults keep the file in the pr tier.

use strict;
use warnings;
use lib 't';
use Test::More;
use Time::HiRes qw(gettimeofday tv_interval);
use SpockTest qw(create_cluster destroy_cluster node_port pg_bin psql_or_bail
                 scalar_query set_guc sub_create sync_nodes poll_query_until
                 wait_for_sub_status wait_for_row restart_node system_or_bail);

my $PGBENCH_SCALE   = $ENV{PGBENCH_SCALE}   // 1;
my $PGBENCH_CLIENTS = $ENV{PGBENCH_CLIENTS} // 8;
my $PGBENCH_JOBS    = $ENV{PGBENCH_JOBS}    // 2;
my $PGBENCH_TIME    = $ENV{PGBENCH_TIME}    // 5;

create_cluster(3, 'three-node cluster');

my $progress_n2 = "spock.progress p JOIN spock.node n ON n.node_id = p.remote_node_id WHERE n.node_name = 'n1'";

# =============================================================================
# The progress row of a subscription
# =============================================================================
note('progress row');
# pgbench's tables are created before the subscription so that the
# structure sync copies them; the subscription does not follow ddl_sql.
system_or_bail(pg_bin() . '/pgbench', '-i', '-q', '-s', $PGBENCH_SCALE, '-h', '127.0.0.1',
               '-p', node_port(1), '-U', 'regression', 'regression');
psql_or_bail(1, "CREATE TABLE public.flush_probe (id int PRIMARY KEY, v text)");

is(scalar_query(2, "SELECT count(*) FROM spock.progress"), '0', 'no progress row before any subscription');
sub_create(2, 'sub_n2_n1', 1, repsets => ['default', 'default_insert_only'], sync_structure => 1, sync_data => 1);
is(scalar_query(2, "SELECT count(*) FROM $progress_n2"), '1', 'the subscription created a progress row for n1');
is(scalar_query(2, "SELECT p.node_id = (SELECT node_id FROM spock.local_node) FROM $progress_n2"), 't',
   'the row belongs to the local node as receiver');

my $lsn_before = scalar_query(1, "SELECT pg_current_wal_lsn()");
psql_or_bail(1, "INSERT INTO flush_probe VALUES (0, 'first')");
ok(sync_nodes(1, 2), 'the first commit was applied');
is(scalar_query(2, "SELECT remote_commit_lsn > '$lsn_before'::pg_lsn FROM $progress_n2"), 't',
   'remote_commit_lsn moved past the commit');
is(scalar_query(2, "SELECT remote_commit_ts FROM $progress_n2"),
   scalar_query(1, "SELECT pg_xact_commit_timestamp(xmin) FROM flush_probe WHERE id = 0"),
   "remote_commit_ts is the provider's commit timestamp");
is(scalar_query(2, "SELECT last_updated_ts >= remote_commit_ts AND received_lsn >= remote_commit_lsn FROM $progress_n2"),
   't', 'the row was updated after the commit it records');
is(scalar_query(2, "SELECT replication_lag_bytes >= 0 FROM spock.lag_tracker WHERE origin_name = 'n1'"), 't',
   'lag_tracker derives its lag from the same row');

# =============================================================================
# Applied commits do not add a WAL flush of their own
# =============================================================================
note('no extra WAL flush per applied commit');
# pg_stat_wal lost wal_sync in PG18, where WAL fsyncs live in pg_stat_io.
my $wal_sync_query = scalar_query(2, "SELECT current_setting('server_version_num')::int >= 180000") eq 't'
    ? "SELECT coalesce(sum(fsyncs), 0)::bigint FROM pg_stat_io WHERE object = 'wal' AND context = 'normal'"
    : "SELECT wal_sync FROM pg_stat_wal";

# Every commit record is flushed, and flushed with fsync() so that the
# counter sees it: with open_datasync, the default on some platforms, no
# fsync call is ever made.
set_guc(2, 'synchronous_commit', 'on');
set_guc(2, 'wal_sync_method', 'fsync');
psql_or_bail(2, 'CHECKPOINT');
# Background processes flush their statistics on their own timer, not on
# request, so the baseline is read after a short pause.
sleep(1);
my $before = scalar_query(2, $wal_sync_query);
like($before, qr/^\d+$/, "baseline WAL fsync count is $before");

my $N = 30;
for my $i (1 .. $N) {
    psql_or_bail(1, "INSERT INTO flush_probe VALUES ($i, 'row')");
}
ok(sync_nodes(1, 2), "all $N commits were applied");
sleep(1);   # as above: wait for the apply worker's statistics to be flushed
my $delta = scalar_query(2, $wal_sync_query) - $before;
# Before the fix every applied commit forced at least one extra sync; after
# it the walwriter drives the flushing and the count stays well below N.
cmp_ok($delta, '<', $N, "$N applied commits caused $delta WAL fsyncs, not one per commit");

# =============================================================================
# Catching up with a backlog writes spock.progress a few times a second
# =============================================================================
note('catching up with a backlog');
psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1')");
ok(wait_for_sub_status(2, 'sub_n2_n1', 'disabled'), 'the subscription is disabled while the backlog builds');

my $history_before = scalar_query(1, "SELECT count(*) FROM pgbench_history");
my $lsn_before_load = scalar_query(1, "SELECT pg_current_wal_lsn()");
system_or_bail(pg_bin() . '/pgbench', '-n', '-T', $PGBENCH_TIME, '-c', $PGBENCH_CLIENTS, '-j', $PGBENCH_JOBS,
               '-h', '127.0.0.1', '-p', node_port(1), '-U', 'regression', 'regression');
my $xacts = scalar_query(1, "SELECT count(*) FROM pgbench_history") - $history_before;
cmp_ok($xacts, '>', 100, "pgbench committed $xacts transactions while the subscription was down");

my $t_catchup = [gettimeofday()];
psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1')");
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 60), 'the subscription is replicating again');
ok(sync_nodes(1, 2, undef, 300), 'n2 caught up with the backlog');
my $catchup_secs = tv_interval($t_catchup);

for my $tbl (qw(pgbench_accounts pgbench_tellers pgbench_history)) {
    is(scalar_query(2, "SELECT count(*) FROM $tbl"), scalar_query(1, "SELECT count(*) FROM $tbl"),
       "$tbl has the same row count on both nodes");
}
note(sprintf('catch-up of %d transactions took %.2fs', $xacts, $catchup_secs));
is(scalar_query(2, "SELECT remote_commit_ts FROM $progress_n2"),
   scalar_query(1, "SELECT max(pg_xact_commit_timestamp(xmin)) FROM pgbench_history"),
   'remote_commit_ts is the timestamp of the last pgbench commit');
is(scalar_query(2, "SELECT remote_commit_lsn > '$lsn_before_load'::pg_lsn AND received_lsn >= remote_commit_lsn FROM $progress_n2"),
   't', 'remote_commit_lsn and received_lsn moved past the backlog');

# =============================================================================
# A forwarded commit older than a direct one
# =============================================================================
note('forwarded commit with an older timestamp');
# AutoDDL carries the CREATE TABLE from n1 to n2; n3 subscribes to nothing
# yet and gets its own copy.
psql_or_bail(1, "CREATE TABLE public.skew_test (id int PRIMARY KEY, val text)");
ok(sync_nodes(1, 2), 'the table definition reached n2');
psql_or_bail(3, "CREATE TABLE public.skew_test (id int PRIMARY KEY, val text)");
for my $n (1, 2, 3) {
    psql_or_bail($n, "SELECT spock.repset_create('skew_set')");
    psql_or_bail($n, "SELECT spock.repset_remove_table('default', 'skew_test') " .
                     "WHERE EXISTS (SELECT 1 FROM spock.tables WHERE relname = 'skew_test' AND set_name = 'default')");
    psql_or_bail($n, "SELECT spock.repset_add_table('skew_set', 'skew_test')");
}
# n1 <- n2 directly; n3 <- n1 with every origin forwarded, so n3 receives
# both n1's own commits and n2's commits through n1.
sub_create(1, 'sub_n1_n2', 2, repsets => ['skew_set'], sync_structure => 0, sync_data => 0);
sub_create(3, 'sub_n3_n1', 1, repsets => ['skew_set'], sync_structure => 0, sync_data => 0,
           extra => "forward_origins := ARRAY['all']");

psql_or_bail(1, "INSERT INTO skew_test VALUES (1, 'settle_check')");
ok(wait_for_row(3, 'skew_test', "val = 'settle_check'"), 'n3 streams live changes from n1');

psql_or_bail(1, "SELECT spock.sub_disable('sub_n1_n2')");
ok(wait_for_sub_status(1, 'sub_n1_n2', 'disabled'), 'n1 stopped receiving from n2');

# Row A on n2 is held back on n2's slot; row B on n1 commits later, so its
# timestamp is newer, yet it reaches n3 first.
psql_or_bail(2, "INSERT INTO skew_test VALUES (2, 'row_from_n2_old')");
# scalar_query() strips whitespace, so take the ISO 8601 'T' form, which
# stays a valid timestamptz literal without its space.
my $ts_a = scalar_query(2, "SELECT to_char(pg_xact_commit_timestamp(xmin), 'YYYY-MM-DD') || 'T' || " .
                           "to_char(pg_xact_commit_timestamp(xmin), 'HH24:MI:SS.USOF') FROM skew_test WHERE id = 2");
ok(poll_query_until(1, "SELECT clock_timestamp() > '$ts_a'::timestamptz + interval '10 ms'"),
   "n1's clock is past row A's commit timestamp");
psql_or_bail(1, "INSERT INTO skew_test VALUES (3, 'row_from_n1_direct')");
ok(wait_for_row(3, 'skew_test', "val = 'row_from_n1_direct'"), 'row B reached n3 before row A was ever delivered to n1');

# Capture the bound before releasing A; later WAL may exceed A's commit LSN.
my $lsn_before_release = scalar_query(1, "SELECT pg_current_wal_lsn()");
psql_or_bail(1, "SELECT spock.sub_enable('sub_n1_n2')");
ok(wait_for_sub_status(1, 'sub_n1_n2', 'replicating'), 'n1 applies and forwards row A');
ok(wait_for_row(3, 'skew_test', "val = 'row_from_n2_old'"), 'row A with the older timestamp converges on n3 after B');
is(scalar_query(3, "SELECT count(*) FROM skew_test"), '3', 'n3 has all three rows');

my $progress_n3 = "spock.progress p JOIN spock.node n ON n.node_id = p.remote_node_id WHERE n.node_name = 'n1'";
ok(poll_query_until(3, "SELECT remote_commit_lsn >= '$lsn_before_release'::pg_lsn FROM $progress_n3"),
   'remote_commit_lsn on n3 advanced past both commits despite the timestamp inversion');
is(scalar_query(3, "SELECT prev_remote_ts < remote_commit_ts FROM $progress_n3"), 't',
   "prev_remote_ts records row A's older timestamp below the retained maximum");

# =============================================================================
# Crash recovery does not invent prev_remote_ts
# =============================================================================
note('crash recovery');
# Flush A and its origin progress so replay cannot mask the recovered value.
psql_or_bail(3, "CHECKPOINT");
restart_node(3, mode => 'immediate');
ok(wait_for_sub_status(3, 'sub_n3_n1', 'replicating', 60), 'n3 replicates again after the crash');
is(scalar_query(3, "SELECT prev_remote_ts IS NULL FROM $progress_n3"), 't',
   'prev_remote_ts is NULL after crash recovery rather than reconstructed');
is(scalar_query(3, "SELECT remote_commit_lsn >= '$lsn_before_release'::pg_lsn FROM $progress_n3"), 't',
   'remote_commit_lsn survived the crash');
psql_or_bail(1, "INSERT INTO skew_test VALUES (4, 'row_after_crash')");
ok(wait_for_row(3, 'skew_test', "val = 'row_after_crash'"), 'replication resumes after the crash');
is(scalar_query(3, "SELECT prev_remote_ts IS NOT NULL FROM $progress_n3"), 't',
   'prev_remote_ts is set again by the next applied commit');

destroy_cluster('teardown');
done_testing();
