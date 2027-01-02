#!/usr/bin/env perl
#
# 402_conflict_tuple_origin.pl - commit timestamp and replication origin of
#                                a row through spock.xact_commit_timestamp_origin()
#
# tier: pr
#
# Conflict resolution decides who wins from the commit timestamp and the
# replication origin that track_commit_timestamp records for a row's xmin.
# spock.xact_commit_timestamp_origin(xid) exposes exactly that pair.  n2
# subscribes to n1.  The test asserts that a locally written row reports its
# own commit time and origin 0, that a replicated row on n2 reports the
# provider's commit time and the provider's spock node id as origin (the
# apply worker sets its session origin to the node id carried by the
# remote transaction), that a local rewrite of that row takes the origin
# back to 0, that an xid without a commit record yields NULLs, and that the
# recorded pair survives a restart and a crash of the subscriber.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster sub_create psql_or_bail
                 scalar_query sync_nodes restart_node wait_for_sub_status);

create_cluster(2, 'two-node cluster');

psql_or_bail(1, "CREATE TABLE origin_t (id int PRIMARY KEY, val text)");
psql_or_bail(2, "CREATE TABLE origin_t (id int PRIMARY KEY, val text)");
sub_create(2, 'sub_n2_n1', 1, repsets => ['default'],
           sync_structure => 0, sync_data => 0);

# (timestamp, roident) of the row with $id on node $n, as "epoch|roident".
# The timestamp is taken as epoch seconds so it carries no whitespace.
sub origin_of {
    my ($n, $id) = @_;
    return scalar_query($n,
        "SELECT extract(epoch FROM o.timestamp)::text || '|' || o.roident::text " .
        "FROM origin_t t, spock.xact_commit_timestamp_origin(t.xmin) o WHERE t.id = $id");
}

note('locally written row');

psql_or_bail(1, "INSERT INTO origin_t VALUES (1, 'one')");
my $n1_ts = scalar_query(1, "SELECT extract(epoch FROM pg_xact_commit_timestamp(xmin))::text FROM origin_t WHERE id = 1");
ok($n1_ts ne '', 'track_commit_timestamp records the commit time of a local insert');
is(origin_of(1, 1), "$n1_ts|0",
   'a locally written row reports its commit time and origin 0');

note('replicated row');

ok(sync_nodes(1, 2), 'the row replicated to n2');
my $n1_id = scalar_query(1, "SELECT node_id FROM spock.node WHERE node_name = 'n1'");
like($n1_id, qr/^\d+$/, 'n1 has a spock node id');
is(origin_of(2, 1), "$n1_ts|$n1_id",
   'a replicated row reports the provider commit time and the provider node id as origin');

note('row rewritten locally');

psql_or_bail(2, "UPDATE origin_t SET val = 'one-local' WHERE id = 1");
my ($n2_ts, $n2_origin) = split /\|/, origin_of(2, 1);
is($n2_origin, '0', 'a local rewrite of a replicated row takes the origin back to 0');
ok($n2_ts > $n1_ts, 'the local rewrite carries a later commit time than the replicated row');

note('xid without a commit record');

is(scalar_query(1, "SELECT (spock.xact_commit_timestamp_origin(NULL)).timestamp IS NULL"), 't',
   'a NULL xid yields a NULL timestamp');
is(scalar_query(1,
       "SELECT o.timestamp IS NULL AND o.roident IS NULL " .
       "FROM spock.xact_commit_timestamp_origin((pg_current_xact_id()::text::bigint + 1000)::text::xid) o"),
   't', 'an xid not yet committed yields NULL timestamp and origin');

note('origin survives a restart and a crash');

psql_or_bail(1, "INSERT INTO origin_t VALUES (2, 'two')");
ok(sync_nodes(1, 2), 'a second row replicated to n2');
my $before = origin_of(2, 2);
like($before, qr/\|$n1_id$/, 'the second row carries the provider node id as origin');

restart_node(2);
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating'), 'sub_n2_n1 replicates after the restart');
is(origin_of(2, 2), $before, 'the commit time and origin are unchanged after a clean restart');

restart_node(2, mode => 'immediate');
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating'), 'sub_n2_n1 replicates after the crash');
is(origin_of(2, 2), $before, 'the commit time and origin are unchanged after a crash');
is(origin_of(2, 1), "$n2_ts|0", 'the locally rewritten row keeps origin 0 after the crash');

destroy_cluster('teardown');
done_testing();
