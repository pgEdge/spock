#!/usr/bin/env perl
#
# 301_apply_group_progress.pl - spock.apply_group_progress(), spock.progress and spock.read_peer_progress()
#
# tier: pr
#
# Every apply group (database, local node, remote node) keeps its
# replication progress in shared memory: the latest remote commit
# timestamp and LSN, the remote insert and received LSNs and the local
# time of the last update.  spock.apply_group_progress() exposes all
# entries, spock.progress the ones of the current database, and
# spock.read_peer_progress() is what a joining node calls on its provider
# to learn how far that provider has applied every other peer.  The test
# cross-wires two nodes and asserts the entries exist per remote node,
# advance exactly to the commit applied, agree with the replication origin,
# and that read_peer_progress() lists peers other than the caller.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(
    create_cluster cross_wire destroy_cluster
    psql_or_bail scalar_query query_rows sync_nodes poll_query_until wait_for_row
);

create_cluster(2, 'two-node cluster');
cross_wire(2, undef, 'nodes subscribed to each other');

my %node_id = map { $_ => scalar_query($_, "SELECT node_id FROM spock.node WHERE node_name = 'n$_'") } 1, 2;
my $dbid = scalar_query(1, "SELECT oid FROM pg_database WHERE datname = current_database()");

note('one progress entry per remote node');

ok(poll_query_until(2, "SELECT count(*) = 1 FROM spock.apply_group_progress() WHERE remote_node_id = $node_id{1}"),
   'n2 has a progress entry for n1 once its apply worker is up');
is(scalar_query(2, "SELECT dbid || '/' || node_id FROM spock.progress WHERE remote_node_id = $node_id{1}"),
   "$dbid/$node_id{2}", 'the entry is keyed by database and local node');
is(scalar_query(2, "SELECT count(*) FROM spock.progress"), '1',
   'spock.progress shows the entries of the current database only');
ok(poll_query_until(1, "SELECT count(*) = 1 FROM spock.progress WHERE remote_node_id = $node_id{2}"),
   'n1 has a progress entry for n2');

note('an applied commit advances the entry');

psql_or_bail(1, "CREATE TABLE prog (id int PRIMARY KEY, val text)");
ok(sync_nodes(1, 2), 'table replicated');
# Rows are waited for directly here rather than with sync_nodes(): a sync
# event moves the replication origin past the last commit, and this section
# asserts that progress and origin agree on the commit.  Timestamps are
# compared as epoch values, which carry no whitespace.
psql_or_bail(1, "INSERT INTO prog VALUES (1, 'one')");
ok(wait_for_row(2, 'prog', 'id = 1'), 'first insert applied on n2');

my $commit_ts  = scalar_query(1, "SELECT extract(epoch FROM pg_xact_commit_timestamp(xmin)) FROM prog WHERE id = 1");
my $commit_lsn = scalar_query(1, "SELECT pg_current_wal_lsn()");
my $entry = "FROM spock.progress WHERE remote_node_id = $node_id{1}";

is(scalar_query(2, "SELECT extract(epoch FROM remote_commit_ts) $entry"), $commit_ts,
   'remote_commit_ts is the commit timestamp of the applied transaction');
is(scalar_query(2, "SELECT remote_commit_lsn <= '$commit_lsn'::pg_lsn AND remote_commit_lsn <> '0/0' $entry"),
   't', 'remote_commit_lsn is set and does not run ahead of the provider');
is(scalar_query(2, "SELECT received_lsn >= remote_commit_lsn $entry"), 't',
   'received_lsn is at or past the last commit');
is(scalar_query(2, "SELECT remote_insert_lsn >= remote_commit_lsn $entry"), 't',
   'remote_insert_lsn is at or past the last commit');
is(scalar_query(2, "SELECT last_updated_ts >= remote_commit_ts $entry"), 't',
   'last_updated_ts is the local apply time, after the remote commit');
is(scalar_query(2, "SELECT p.remote_commit_lsn = s.remote_lsn FROM spock.progress p, " .
                   "pg_replication_origin_status s, spock.subscription sub " .
                   "WHERE sub.sub_name = 'sub_n2_n1' AND s.external_id = sub.sub_slot_name " .
                   "AND p.remote_node_id = $node_id{1}"),
   't', 'remote_commit_lsn agrees with the replication origin of the subscription');

psql_or_bail(1, "INSERT INTO prog VALUES (2, 'two')");
ok(wait_for_row(2, 'prog', 'id = 2'), 'second insert applied on n2');
my $commit_ts2 = scalar_query(1, "SELECT extract(epoch FROM pg_xact_commit_timestamp(xmin)) FROM prog WHERE id = 2");
is(scalar_query(2, "SELECT extract(epoch FROM remote_commit_ts) $entry"), $commit_ts2,
   'remote_commit_ts moves to the newer commit');
is(scalar_query(2, "SELECT extract(epoch FROM prev_remote_ts) $entry"), $commit_ts2,
   'prev_remote_ts follows the stream order');
cmp_ok($commit_ts2, '>', $commit_ts, 'the entry only moves forward');

note('progress is kept per direction');

psql_or_bail(2, "INSERT INTO prog VALUES (3, 'three')");
ok(wait_for_row(1, 'prog', 'id = 3'), 'insert on n2 applied on n1');
is(scalar_query(1, "SELECT extract(epoch FROM remote_commit_ts) FROM spock.progress WHERE remote_node_id = $node_id{2}"),
   scalar_query(2, "SELECT extract(epoch FROM pg_xact_commit_timestamp(xmin)) FROM prog WHERE id = 3"),
   'n1 records the commit timestamp of the transaction it applied from n2');
is(scalar_query(2, "SELECT extract(epoch FROM remote_commit_ts) $entry"), $commit_ts2,
   'n2 does not count its own transaction as progress from n1');

note('read_peer_progress lists the peers of the provider');

# n1 is the provider a joining node would ask; the slot it serves n2 through
# is a real slot there, so the header row carries its restart_lsn.
my $slot = scalar_query(2, "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n2_n1'");
my @rows = query_rows(1,
    "SELECT lsn, remote_node_id, remote_commit_lsn FROM spock.read_peer_progress('$slot', $node_id{1}, 0) " .
    "ORDER BY remote_node_id NULLS FIRST");
is(scalar @rows, 2, 'a header row plus one row per peer of n1');
is($rows[0][0], scalar_query(1, "SELECT restart_lsn FROM pg_replication_slots WHERE slot_name = '$slot'"),
   'the header row carries the restart_lsn of the named slot');
is($rows[0][1], '', 'the header row names no peer');
is($rows[1][1], $node_id{2}, 'the peer row is for n2, the node n1 subscribes to');
is($rows[1][2], scalar_query(1,
    "SELECT remote_lsn FROM pg_replication_origin_status s, spock.subscription sub " .
    "WHERE sub.sub_name = 'sub_n1_n2' AND s.external_id = sub.sub_slot_name"),
   'the peer row reports the origin remote_lsn, the durable applied position');

is(scalar_query(1, "SELECT count(*) || '/' || count(remote_node_id) " .
                   "FROM spock.read_peer_progress('$slot', $node_id{1}, $node_id{2})"),
   '1/0', 'the asking node itself is left out of the peer rows');

destroy_cluster('teardown');
done_testing();
