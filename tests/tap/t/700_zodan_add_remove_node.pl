#!/usr/bin/env perl
#
# 700_zodan_add_remove_node.pl - zodan add_node joins a node, remove_node takes it out
#
# tier: pr
#
# Zodan (samples/Z0DAN) is the SQL procedure set that grows and shrinks a
# spock cluster: spock.add_node() run on a blank node copies the schema and
# data of a source node, subscribes the new node to every existing node and
# every existing node to it; spock.remove_node() run on a member drops the
# subscriptions, slots, replication sets and node registration everywhere.
#
# The test starts from one node, adds a second with add_node, adds a third
# to the resulting pair, and removes the third again.  It asserts the
# cluster membership and subscriptions on every node after each step, that
# the copied data and the user replication set arrived, that the pgedge_ace
# schema (spock.reserved_object, exclude_from_dump) did not, that rows flow
# in every direction once a node has joined, and that the two remaining
# nodes still replicate after the removal.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster psql psql_or_bail psql_ok
                 scalar_query node_conninfo node_name
                 zodan_load zodan_add_node zodan_remove_node
                 wait_for_sub_status wait_for_row sync_nodes poll_query_until);

create_cluster(3, 'three instances: n1 a single-node cluster, n2 and n3 blank');
zodan_load(2, blank => 1);
zodan_load(3, blank => 1);

# Nodes of the cluster as n$node sees them, and the enabled subscriptions it
# holds with their status.
sub members      { scalar_query($_[0], "SELECT string_agg(node_name, ',' ORDER BY node_name) FROM spock.node") }
sub subscriptions {
    scalar_query($_[0], "SELECT string_agg(subscription_name || ':' || status, ',' ORDER BY subscription_name) "
                      . "FROM spock.sub_show_status()");
}
sub table_count  { scalar_query($_[0], "SELECT count(*) FROM public.t_add") }

# ---------------------------------------------------------------------------
note('data on the source before any node joins');
# ---------------------------------------------------------------------------

psql_or_bail(1, q{
    CREATE TABLE public.t_add (id int PRIMARY KEY, v text);
    SELECT spock.repset_create('zodan_set', true, true, true, true);
    SELECT spock.repset_remove_table('default', 'public.t_add');
    SELECT spock.repset_add_table('zodan_set', 'public.t_add');
    INSERT INTO public.t_add VALUES (1, 'one'), (2, 'two'), (3, 'three');
    CREATE SCHEMA pgedge_ace;
    CREATE TABLE pgedge_ace.ace_meta (id int PRIMARY KEY, note text);
    INSERT INTO pgedge_ace.ace_meta VALUES (1, 'alpha');
});
is(members(1), 'n1', 'n1 is a single-node cluster');

# ---------------------------------------------------------------------------
note('health_check before the join');
# ---------------------------------------------------------------------------

my ($rc, $out, $err) = psql(2, "CALL spock.health_check('n1', '" . node_conninfo(1)
    . "', 'n2', '" . node_conninfo(2) . "', 'pre')");
is($rc, 0, 'health_check pre runs on the blank node');
unlike($err, qr/^FAIL:/m, 'health_check pre reports no failed check') or diag($err);
like($err, qr/Checks Failed: 0/, 'health_check pre counts no failure');

# ---------------------------------------------------------------------------
note('add_node: a second node joins a single node');
# ---------------------------------------------------------------------------

($rc, $out, $err) = zodan_add_node(2, 1);
is($rc, 0, 'add_node n2 from n1 succeeds') or diag($err);
is(scalar_query(2, "SELECT count(*) FROM spock.local_node"), '1', 'n2 is registered as a spock node');
is(members(1), 'n1,n2', 'n1 sees n1 and n2');
is(members(2), 'n1,n2', 'n2 sees n1 and n2');
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 60), 'n2 replicates from n1');
ok(wait_for_sub_status(1, 'sub_n2_n1', 'replicating', 60), 'n1 replicates from n2');
is(table_count(2), '3', 'the data of t_add was copied to n2');
is(scalar_query(2, "SELECT count(*) FROM spock.replication_set WHERE set_name = 'zodan_set'"), '1',
   'the user replication set zodan_set exists on n2');
is(scalar_query(2, "SELECT set_name FROM spock.tables WHERE relname = 't_add'"), 'zodan_set',
   't_add is in zodan_set on n2, as on n1');
is(scalar_query(2, "SELECT count(*) FROM pg_namespace WHERE nspname = 'pgedge_ace'"), '0',
   'the pgedge_ace schema was left out of the copy');

($rc, $out, $err) = psql(2, "CALL spock.health_check('n1', '" . node_conninfo(1)
    . "', 'n2', '" . node_conninfo(2) . "', 'post')");
is($rc, 0, 'health_check post runs on the new node');
like($err, qr/PASS: New node n2 has active subscriptions/, 'health_check post sees n2 subscribed');

# ---------------------------------------------------------------------------
note('rows flow in both directions after the join');
# ---------------------------------------------------------------------------

psql_or_bail(1, "INSERT INTO public.t_add VALUES (4, 'from n1')");
ok(wait_for_row(2, 'public.t_add', "id = 4"), 'a row from n1 reaches n2');
psql_or_bail(2, "INSERT INTO public.t_add VALUES (5, 'from n2')");
ok(wait_for_row(1, 'public.t_add', "id = 5"), 'a row from n2 reaches n1');

# ---------------------------------------------------------------------------
note('add_node: a third node joins the pair');
# ---------------------------------------------------------------------------

($rc, $out, $err) = zodan_add_node(3, 1);
is($rc, 0, 'add_node n3 from n1 succeeds') or diag($err);
is(members($_), 'n1,n2,n3', "n$_ sees n1, n2 and n3") for 1 .. 3;
ok(wait_for_sub_status(3, 'sub_n1_n3', 'replicating', 60), 'n3 replicates from n1');
ok(wait_for_sub_status(3, 'sub_n2_n3', 'replicating', 60), 'n3 replicates from n2');
ok(wait_for_sub_status(1, 'sub_n3_n1', 'replicating', 60), 'n1 replicates from n3');
ok(wait_for_sub_status(2, 'sub_n3_n2', 'replicating', 60), 'n2 replicates from n3');
is(subscriptions(1), 'sub_n2_n1:replicating,sub_n3_n1:replicating', 'n1 holds exactly its two subscriptions');
is(subscriptions(2), 'sub_n1_n2:replicating,sub_n3_n2:replicating', 'n2 holds exactly its two subscriptions');
is(subscriptions(3), 'sub_n1_n3:replicating,sub_n2_n3:replicating', 'n3 holds exactly its two subscriptions');
is(table_count(3), table_count(1), 'n3 holds every row n1 has');

psql_or_bail(3, "INSERT INTO public.t_add VALUES (6, 'from n3')");
ok(wait_for_row(1, 'public.t_add', "id = 6"), 'a row from n3 reaches n1');
ok(wait_for_row(2, 'public.t_add', "id = 6"), 'a row from n3 reaches n2');
psql_or_bail(2, "INSERT INTO public.t_add VALUES (7, 'from n2 after n3')");
ok(wait_for_row(3, 'public.t_add', "id = 7"), 'a row from n2 reaches n3');

# ---------------------------------------------------------------------------
note('remove_node: the third node leaves');
# ---------------------------------------------------------------------------

my $slots_n1_before = scalar_query(1, "SELECT count(*) FROM pg_replication_slots");
($rc, $out, $err) = zodan_remove_node(3);
is($rc, 0, 'remove_node on n3 succeeds') or diag($err);
is(members(1), 'n1,n2', 'n1 no longer lists n3');
is(members(2), 'n1,n2', 'n2 no longer lists n3');
is(subscriptions(1), 'sub_n2_n1:replicating', 'n1 keeps only its subscription to n2');
is(subscriptions(2), 'sub_n1_n2:replicating', 'n2 keeps only its subscription to n1');
ok(poll_query_until(1, "SELECT count(*) FROM pg_replication_slots", $slots_n1_before - 1, 30),
   'the slot n3 used on n1 is gone');
is(scalar_query(3, "SELECT count(*) FROM spock.subscription"), '0', 'n3 has no subscription left');
is(scalar_query(3, "SELECT count(*) FROM spock.node"), '0', 'n3 has no node registration left');

psql_or_bail(1, "INSERT INTO public.t_add VALUES (8, 'after removal')");
ok(wait_for_row(2, 'public.t_add', "id = 8"), 'n1 and n2 still replicate after n3 left');

destroy_cluster('teardown');
done_testing();
