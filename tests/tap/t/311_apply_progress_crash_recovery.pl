#!/usr/bin/env perl
#
# 311_apply_progress_crash_recovery.pl - spock.progress survives clean restarts and crashes
#
# tier: pr
#
# The apply progress (spock.progress / spock.apply_group_progress()) lives
# in shared memory.  It is written to spock/resource.dat only at clean
# shutdown (and after add_node and table sync); a CHECKPOINT does not
# rewrite it.  On a start after a crash shared memory is reseeded from
# that file, which may be stale or lack entries, and the apply worker's
# reconcile_progress_with_origin() then takes the durable replication
# origin as the truth: a stale remote_commit_lsn is advanced to the
# origin's LSN, a missing entry is created from it, and the cleared
# remote_commit_ts is recovered by scanning pg_commit_ts.  The test drives
# a subscriber through a clean restart, a CHECKPOINT and crashes, and
# asserts the progress after each, including the stale-entry and
# missing-entry cases of a crash with a second provider subscribed after
# the last clean shutdown.  remote_insert_lsn is not restored by the crash
# itself; it is repopulated by the data messages after the reconnect.

use strict;
use warnings;
use lib 't';
use Test::More;
use Digest::MD5 qw(md5_hex);
use SpockTest qw(
    create_cluster destroy_cluster node_datadir
    psql_or_bail scalar_query sub_create sync_nodes
    stop_node start_node kill_node
    wait_for_sub_status wait_for_table_count poll_query_until
);

create_cluster(3, 'three-node cluster: n2 subscribes to n1, later to n3');

my $resource_dat = node_datadir(2) . '/spock/resource.dat';
my %node_id = map { $_ => scalar_query($_, "SELECT node_id FROM spock.node WHERE node_name = 'n$_'") } 1, 3;
my $n1_entry = "FROM spock.progress WHERE remote_node_id = $node_id{1}";
my $n3_entry = "FROM spock.progress WHERE remote_node_id = $node_id{3}";

sub md5_of_file {
    my ($path) = @_;
    open(my $fh, '<', $path) or return '';
    local $/;
    my $d = <$fh>;
    close($fh);
    return md5_hex($d // '');
}

note('progress after the first commits');

psql_or_bail($_, "CREATE TABLE progress_t (id int PRIMARY KEY, val text)") for 1, 2;
sub_create(2, 'sub_n1', 1, repsets => ['default'], sync_structure => 0, sync_data => 0);

psql_or_bail(1, "INSERT INTO progress_t SELECT g, 'r1_' || g FROM generate_series(1, 50) g");
ok(wait_for_table_count(2, 'progress_t', 50), 'first 50 rows applied');
my $prov_lsn = scalar_query(1, "SELECT pg_current_wal_lsn()");
is(scalar_query(2, "SELECT count(*) $n1_entry"), '1', 'n2 has one progress entry for n1');
is(scalar_query(2, "SELECT remote_commit_lsn <= '$prov_lsn'::pg_lsn AND remote_commit_lsn <> '0/0' $n1_entry"),
   't', 'remote_commit_lsn is set and not past the provider');
is(scalar_query(2, "SELECT remote_insert_lsn <= '$prov_lsn'::pg_lsn AND remote_insert_lsn <> '0/0' $n1_entry"),
   't', 'remote_insert_lsn is set and not past the provider');
is(scalar_query(2, "SELECT remote_commit_ts IS NOT NULL $n1_entry"), 't', 'remote_commit_ts is set');

note('a clean restart keeps the progress through resource.dat');

my $before_ts = scalar_query(2, "SELECT extract(epoch FROM remote_commit_ts) $n1_entry");
stop_node(2);
ok(-f $resource_dat, 'resource.dat written on clean stop');
start_node(2);
ok(poll_query_until(2, "SELECT extract(epoch FROM remote_commit_ts) = $before_ts $n1_entry"),
   'remote_commit_ts is the same after the clean restart');
ok(wait_for_sub_status(2, 'sub_n1', 'replicating', 30), 'subscription replicating after the clean restart');

note('CHECKPOINT does not rewrite resource.dat');

# More commits so that the file is now stale against shared memory; a
# checkpoint that rewrote the file would change its content.
psql_or_bail(1, "INSERT INTO progress_t SELECT g, 'r2_' || g FROM generate_series(51, 100) g");
ok(wait_for_table_count(2, 'progress_t', 100), 'next 50 rows applied');
my $before_md5   = md5_of_file($resource_dat);
my $before_mtime = (stat($resource_dat))[9];
psql_or_bail(2, 'CHECKPOINT');
is(md5_of_file($resource_dat), $before_md5, 'resource.dat content unchanged by CHECKPOINT');
is((stat($resource_dat))[9], $before_mtime, 'resource.dat mtime unchanged by CHECKPOINT');

note('a crash with a stale resource.dat recovers from the replication origin');

my $pre_lsn = scalar_query(2, "SELECT remote_commit_lsn $n1_entry");
is(scalar_query(2, "SELECT s.remote_lsn FROM pg_replication_origin_status s, spock.subscription sub " .
                   "WHERE sub.sub_name = 'sub_n1' AND s.external_id = sub.sub_slot_name"),
   $pre_lsn, 'before the crash shared memory and the replication origin agree');

# Make the origin's position durable before the kill: otherwise recovery
# could roll the origin back to the file's value and reconcile would find
# nothing stale.
psql_or_bail(2, 'CHECKPOINT');
kill_node(2);
start_node(2);
ok(poll_query_until(2, "SELECT remote_commit_lsn = '$pre_lsn'::pg_lsn $n1_entry", 't', 60),
   'remote_commit_lsn is back at the pre-crash value, recovered from the origin');
ok(poll_query_until(2, "SELECT remote_commit_ts IS NOT NULL $n1_entry", 't', 60),
   'remote_commit_ts is recovered from pg_commit_ts');
ok(wait_for_sub_status(2, 'sub_n1', 'replicating', 60), 'subscription replicating after the crash');
is(scalar_query(2, "SELECT count(*) FROM progress_t"), '100', 'no row lost or duplicated by the crash');

psql_or_bail(1, "INSERT INTO progress_t SELECT g, 'r3_' || g FROM generate_series(101, 150) g");
ok(wait_for_table_count(2, 'progress_t', 150), 'rows written after the crash are applied');
$prov_lsn = scalar_query(1, "SELECT pg_current_wal_lsn()");
is(scalar_query(2, "SELECT remote_insert_lsn <> '0/0' AND remote_insert_lsn <= '$prov_lsn'::pg_lsn $n1_entry"),
   't', 'remote_insert_lsn is repopulated by the data messages after the reconnect');
is(scalar_query(2, "SELECT remote_commit_lsn > '$pre_lsn'::pg_lsn $n1_entry"), 't',
   'remote_commit_lsn moves on past the pre-crash value');

note('a crash with a stale entry and a missing entry in resource.dat');

# The file now holds the n1 entry as of this clean stop.  n3 is subscribed
# only afterwards, so the file has no entry for it, and n1 advances past
# what the file says before the next crash.
stop_node(2);
start_node(2);
ok(wait_for_sub_status(2, 'sub_n1', 'replicating', 30), 'subscription to n1 replicating after the second clean restart');

psql_or_bail($_, "CREATE TABLE progress_n3 (id int PRIMARY KEY, val text)") for 2, 3;
sub_create(2, 'sub_n3', 3, repsets => ['default'], sync_structure => 0, sync_data => 0);
psql_or_bail(3, "INSERT INTO progress_n3 SELECT g, 'n3_' || g FROM generate_series(1, 50) g");
ok(wait_for_table_count(2, 'progress_n3', 50), 'rows from n3 applied');
psql_or_bail(1, "INSERT INTO progress_t SELECT g, 'r4_' || g FROM generate_series(151, 200) g");
ok(wait_for_table_count(2, 'progress_t', 200), 'more rows from n1 applied after the clean stop');
is(scalar_query(2, "SELECT count(*) FROM spock.progress"), '2', 'n2 has progress entries for n1 and n3');

my $n1_lsn = scalar_query(2, "SELECT remote_commit_lsn $n1_entry");
my $n3_lsn = scalar_query(2, "SELECT remote_commit_lsn $n3_entry");
like($n3_lsn, qr{^[0-9A-F]+/[0-9A-F]+$}i, "n3 entry has a commit lsn ($n3_lsn) that is not in resource.dat");

psql_or_bail(2, 'CHECKPOINT');
kill_node(2);
start_node(2);
ok(poll_query_until(2, "SELECT count(*) = 2 FROM spock.progress WHERE remote_commit_lsn <> '0/0'", 't', 60),
   'both entries are populated after the crash');
is(scalar_query(2, "SELECT remote_commit_lsn $n1_entry"), $n1_lsn,
   'stale entry: n1 remote_commit_lsn is the pre-crash value, taken from the origin');
is(scalar_query(2, "SELECT remote_commit_lsn $n3_entry"), $n3_lsn,
   'missing entry: n3 remote_commit_lsn is the pre-crash value, created from the origin');
ok(wait_for_sub_status(2, 'sub_n1', 'replicating', 60), 'subscription to n1 replicating after the crash');
ok(wait_for_sub_status(2, 'sub_n3', 'replicating', 60), 'subscription to n3 replicating after the crash');
is(scalar_query(2, "SELECT count(*) FROM progress_t"), '200', 'rows from n1 intact after the crash');
is(scalar_query(2, "SELECT count(*) FROM progress_n3"), '50', 'rows from n3 intact after the crash');

destroy_cluster('teardown');
done_testing();
