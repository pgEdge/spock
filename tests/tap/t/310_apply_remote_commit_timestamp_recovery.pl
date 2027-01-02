#!/usr/bin/env perl
#
# 310_apply_remote_commit_timestamp_recovery.pl - remote_commit_ts recovery from pg_commit_ts after a crash
#
# tier: pr
#
# After a crash the subscriber's resource.dat is stale against the
# replication origin, so reconcile_progress_with_origin() takes the
# origin's LSN and clears remote_commit_ts in spock.progress.  Instead of
# leaving it NULL until the next commit arrives, the apply worker runs
# recover_progress_timestamps_from_commit_ts(), which scans pg_commit_ts
# backward for the newest commit of that origin and repopulates the
# timestamp.  After a clean restart the file agrees with the origin and
# the scan is skipped.  The test asserts both: the "file in sync with
# origin, skipping scan" log line and the preserved timestamp after a
# clean restart, and a non-NULL recovered timestamp plus an advanced
# commit LSN after a crash.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(
    create_cluster destroy_cluster node_datadir
    psql_or_bail scalar_query sub_create
    stop_node start_node kill_node
    wait_for_sub_status wait_for_table_count poll_query_until
    log_offset log_since wait_for_log log_matches
);

my $SKIP_LOG = qr/ts recovery: file in sync with origin, skipping scan/;
my $SCAN_LOG = qr/ts recovery: scanned \d+ xids, found \d+ commits/;

create_cluster(2, 'provider and subscriber cluster');

psql_or_bail($_, "CREATE TABLE ts_recovery (id int PRIMARY KEY, val text)") for 1, 2;
sub_create(2, 'sub_ts', 1, repsets => ['default'], sync_structure => 0, sync_data => 0);
my $entry = "FROM spock.progress";

note('timestamp after the first commits');

psql_or_bail(1, "INSERT INTO ts_recovery SELECT g, 'r1_' || g FROM generate_series(1, 50) g");
ok(wait_for_table_count(2, 'ts_recovery', 50), 'first 50 rows applied');
my $pre_ts = scalar_query(2, "SELECT extract(epoch FROM remote_commit_ts) $entry");
like($pre_ts, qr/^\d+(\.\d+)?$/, "remote_commit_ts is set ($pre_ts)");

note('a clean restart skips the recovery scan');

my $off = log_offset(2);
stop_node(2);
ok(-f node_datadir(2) . '/spock/resource.dat', 'resource.dat written on clean stop');
start_node(2);
ok(wait_for_sub_status(2, 'sub_ts', 'replicating', 30), 'replicating after the clean restart');
ok(wait_for_log(2, $SKIP_LOG, $off, 15), 'the apply worker logs that the file is in sync and skips the scan');
is(log_matches(2, $SCAN_LOG, $off), 0, 'no scan was run for the clean restart');
is(scalar_query(2, "SELECT extract(epoch FROM remote_commit_ts) $entry"), $pre_ts,
   'remote_commit_ts is preserved across the clean restart');

note('a crash after more commits recovers the timestamp by scanning pg_commit_ts');

# More commits: the origin advances past the file's snapshot.
psql_or_bail(1, "INSERT INTO ts_recovery SELECT g, 'r2_' || g FROM generate_series(51, 100) g");
ok(wait_for_table_count(2, 'ts_recovery', 100), 'next 50 rows applied');
my $pre_lsn = scalar_query(2, "SELECT remote_commit_lsn $entry");
my $pre_ts2 = scalar_query(2, "SELECT extract(epoch FROM remote_commit_ts) $entry");
cmp_ok($pre_ts2, '>', $pre_ts, 'remote_commit_ts advanced with the new commits');

# Make the origin durable past the file's snapshot before the kill, so
# that reconcile sees the file as stale rather than in sync.
psql_or_bail(2, 'CHECKPOINT');
$off = log_offset(2);
kill_node(2);
start_node(2);

# Both conditions together prove the two steps ran: resource.dat alone
# would reseed the first-round commit_lsn, which is strictly lower, and
# reconcile clears the timestamp, so a non-NULL one came from the scan.
ok(poll_query_until(2, "SELECT remote_commit_lsn >= '$pre_lsn'::pg_lsn AND remote_commit_ts IS NOT NULL $entry",
                    't', 60),
   'reconcile advanced remote_commit_lsn and the scan repopulated remote_commit_ts');
ok(wait_for_log(2, $SCAN_LOG, $off, 15), 'the apply worker logs the pg_commit_ts scan');
is(log_matches(2, $SKIP_LOG, $off), 0, 'the scan was not skipped after the crash');
is(scalar_query(2, "SELECT extract(epoch FROM remote_commit_ts) $entry"), $pre_ts2,
   'the recovered remote_commit_ts is the timestamp of the last applied commit');
ok(wait_for_sub_status(2, 'sub_ts', 'replicating', 60), 'replicating after the crash');
is(scalar_query(2, "SELECT count(*) FROM ts_recovery"), '100', 'no row lost or duplicated by the crash');

destroy_cluster('teardown');
done_testing();
