#!/usr/bin/env perl
#
# 703_zodan_add_node_failure.pl - add_node fails at once when a step breaks, and remove_node cleans up
#
# tier: daily
#
# spock.add_node() runs in phases against several nodes over dblink.  When a
# step fails on any node the procedure must stop with that error straight
# away rather than wait for a timeout, and must leave the cluster in a
# state that spock.remove_node() on the new node clears, so that the join
# can be run again.  Each phase failure used to be reported as a NOTICE
# and the procedure went on to wait for a sync that could never come.
#
# The test breaks one step at a time by renaming the function it calls
# (spock.sync_event on the source, pg_replication_slot_advance on a peer,
# spock.sub_create on the source) or by making the structure copy fail
# (a function that already exists on the new node), asserts the failure,
# its speed and its error text, cleans up with remove_node and asserts
# that nothing is left on the other nodes, and finally joins both nodes.

use strict;
use warnings;
use lib 't';
use Test::More;
use Time::HiRes qw(time);
use SpockTest qw(create_cluster destroy_cluster psql_or_bail scalar_query
                 zodan_load zodan_add_node zodan_remove_node
                 wait_for_sub_status);

create_cluster(3, 'three instances: n1 a single-node cluster, n2 and n3 blank');
zodan_load(2, blank => 1);
zodan_load(3, blank => 1);
psql_or_bail(1, "CREATE TABLE public.t_fail (id int PRIMARY KEY, v text); INSERT INTO public.t_fail VALUES (1, 'one')");

# Any wait inside add_node gives up after this many seconds without
# progress; a failure must come back well before that.
my $sync_timeout = 90;

sub members { scalar_query($_[0], "SELECT string_agg(node_name, ',' ORDER BY node_name) FROM spock.node") }

# A failed add_node of n$new, with the failure's name, must fail before the
# timeout and name the broken step.
sub add_node_fails {
    my ($new, $src, $pattern, $what) = @_;
    my $t0 = time();
    my ($rc, $out, $err) = zodan_add_node($new, $src,
        pre_sql => "SET spock.sync_timeout = $sync_timeout");
    my $elapsed = time() - $t0;
    isnt($rc, 0, "add_node n$new fails when $what");
    cmp_ok($elapsed, '<', $sync_timeout, sprintf('it failed at once (%.0fs), not on the timeout', $elapsed));
    like($err, $pattern, 'the error names the broken step');
    return $err;
}

# remove_node on n$node must leave no trace of it on the members in @peers.
sub cleanup_leaves_nothing {
    my ($node, @peers) = @_;
    my ($rc, $out, $err) = zodan_remove_node($node);
    is($rc, 0, "remove_node on n$node succeeds after the failed join") or diag($err);
    is(scalar_query($node, "SELECT count(*) FROM spock.subscription"), '0', "n$node has no subscription left");
    is(scalar_query($node, "SELECT count(*) FROM spock.node"), '0', "n$node has no node registration left");
    for my $peer (@peers) {
        is(scalar_query($peer, "SELECT count(*) FROM spock.node WHERE node_name = 'n$node'"), '0',
           "n$peer no longer lists n$node");
        is(scalar_query($peer, "SELECT count(*) FROM pg_replication_slots WHERE slot_name LIKE '%\\_n$node'"), '0',
           "n$peer holds no slot for n$node");
        is(scalar_query($peer, "SELECT count(*) FROM spock.subscription s JOIN spock.node n ON n.node_id = s.sub_origin "
                             . "WHERE n.node_name = 'n$node'"), '0',
           "n$peer has no subscription to n$node");
    }
}

# A failure after the copy leaves the copied table on n$node; a node must be
# blank to join, and remove_node does not drop user data.
sub blank_again {
    my ($node) = @_;
    psql_or_bail($node, "DROP TABLE public.t_fail");
    is(scalar_query($node, "SELECT count(*) FROM pg_tables WHERE schemaname = 'public'"), '0',
       "n$node is blank again once the copied table is dropped");
}

# ---------------------------------------------------------------------------
note('the sync event on the source fails');
# ---------------------------------------------------------------------------

psql_or_bail(1, "ALTER FUNCTION spock.sync_event(boolean) RENAME TO sync_event_renamed");
add_node_fails(2, 1, qr/sync_event/, 'spock.sync_event is missing on the source');
psql_or_bail(1, "ALTER FUNCTION spock.sync_event_renamed(boolean) RENAME TO sync_event");
cleanup_leaves_nothing(2, 1);

my ($rc, $out, $err) = zodan_add_node(2, 1);
is($rc, 0, 'add_node n2 from n1 succeeds after the cleanup') or diag($err);
is(members(1), 'n1,n2', 'n1 and n2 form the cluster');
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 60), 'n2 replicates from n1');
ok(wait_for_sub_status(1, 'sub_n2_n1', 'replicating', 60), 'n1 replicates from n2');

# ---------------------------------------------------------------------------
note('the structure copy fails on the new node');
# ---------------------------------------------------------------------------

# The same function on the source and on the blank node: pg_restore of the
# structure dump stops on the duplicate (--exit-on-error), the sync worker
# disables the subscription, and add_node must report that instead of
# waiting for a copy that cannot finish.
psql_or_bail($_, 'CREATE FUNCTION public.dup_fn() RETURNS int LANGUAGE sql AS $$ SELECT 1 $$') for 1, 3;
add_node_fails(3, 1, qr/subscription sub_n1_n3 .*disabled/, 'the structure copy fails on the new node');
# The restore ran in one transaction, so n3 is blank apart from its own
# function; n1's copy goes too (and reaches n2 through ddl replication), or
# every later copy would bring it back.
psql_or_bail($_, "DROP FUNCTION public.dup_fn()") for 1, 3;
cleanup_leaves_nothing(3, 1, 2);
is(scalar_query(3, "SELECT count(*) FROM pg_tables WHERE schemaname = 'public'"), '0', 'n3 holds no copied table');

# ---------------------------------------------------------------------------
note('the slot advance on a peer fails');
# ---------------------------------------------------------------------------

# Only a third node needs its slot on a peer advanced, so the join of n2
# above did not reach this step.  The failure comes after the copy.
psql_or_bail(2, "ALTER FUNCTION pg_catalog.pg_replication_slot_advance RENAME TO pg_replication_slot_advance_renamed");
add_node_fails(3, 1, qr/pg_replication_slot_advance/, 'pg_replication_slot_advance is missing on a peer');
psql_or_bail(2, "ALTER FUNCTION pg_catalog.pg_replication_slot_advance_renamed RENAME TO pg_replication_slot_advance");
cleanup_leaves_nothing(3, 1, 2);
blank_again(3);

# ---------------------------------------------------------------------------
note('the subscription creation on the source fails');
# ---------------------------------------------------------------------------

# The source subscribes to the new node last (Phase 10), after the copy.
psql_or_bail(1, "ALTER FUNCTION spock.sub_create RENAME TO sub_create_renamed");
add_node_fails(3, 1, qr/sub_create/, 'spock.sub_create is missing on the source');
psql_or_bail(1, "ALTER FUNCTION spock.sub_create_renamed RENAME TO sub_create");
cleanup_leaves_nothing(3, 1, 2);
blank_again(3);

# ---------------------------------------------------------------------------
note('the join succeeds once nothing is broken');
# ---------------------------------------------------------------------------

($rc, $out, $err) = zodan_add_node(3, 1);
is($rc, 0, 'add_node n3 from n1 succeeds') or diag($err);
is(members($_), 'n1,n2,n3', "n$_ sees all three members") for 1 .. 3;
for my $node (1 .. 3) {
    my @subs = map { "sub_n${_}_n$node" } grep { $_ != $node } 1 .. 3;
    ok(wait_for_sub_status($node, $_, 'replicating', 60), "$_ replicates on n$node") for @subs;
    is(scalar_query($node, "SELECT count(*) FROM spock.subscription WHERE sub_enabled"), '2',
       "n$node has exactly two enabled subscriptions");
}
is(scalar_query(3, "SELECT count(*) FROM public.t_fail"), '1', 'the data was copied to n3');

destroy_cluster('teardown');
done_testing();
