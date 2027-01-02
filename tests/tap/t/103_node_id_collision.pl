#!/usr/bin/env perl
#
# 103_node_id_collision.pl - two nodes that share a node_id cannot be wired
#
# tier: pr
#
# A node_id is derived locally from the node name at node_create() time and
# travels on the wire as the replication origin id, so two independently
# created nodes can end up with the same id.  The test makes n2's id collide
# with n1's by editing the catalog before the nodes are wired, then shows
# what the operator sees: sub_create() in either direction fails on the
# duplicate node row, both catalogs stay as they were, no subscription row
# survives, and no structure sync ran on the joining side.  Cluster-merge
# cases where the colliding node is a third party are out of scope.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster node_conninfo
                 psql_or_bail psql_fails scalar_query);

create_cluster(2, 'two nodes, not yet wired');

my $id_n1 = scalar_query(1, "SELECT node_id FROM spock.node WHERE node_name = 'n1'");
my $id_n2 = scalar_query(2, "SELECT node_id FROM spock.node WHERE node_name = 'n2'");
isnt($id_n1, $id_n2, 'n1 and n2 start with distinct ids');
is(scalar_query(1, "SELECT count(*) FROM spock.node"), '1', 'n1 knows only itself');
is(scalar_query(2, "SELECT count(*) FROM spock.node"), '1', 'n2 knows only itself');

psql_or_bail(1, "CREATE TABLE public.collision (id serial PRIMARY KEY, x integer); " .
                "INSERT INTO public.collision (x) VALUES (42)");

note('make n2 carry n1\'s id');

# local_node.node_id has no ON UPDATE CASCADE, so it is updated by hand with
# FK triggers off; node_interface and replication_set cascade by themselves.
psql_or_bail(2, "BEGIN; SET LOCAL session_replication_role = replica; " .
                "UPDATE spock.node SET node_id = $id_n1 WHERE node_id = $id_n2; " .
                "UPDATE spock.local_node SET node_id = $id_n1 WHERE node_id = $id_n2; COMMIT");
is(scalar_query(2, "SELECT node_id FROM spock.local_node"), $id_n1,
   'n2.local_node now carries n1\'s id');
is(scalar_query(2, "SELECT node_id FROM spock.node WHERE node_name = 'n2'"), $id_n1,
   'n2\'s own node row now carries n1\'s id');

note('sub_create fails in both directions');

my $collision = qr/duplicate key|unique constraint|already exists|collides with existing node/i;
psql_fails(2, "SELECT spock.sub_create('sub_n2_n1', '" . node_conninfo(1) . "', " .
              "ARRAY['default', 'default_insert_only', 'ddl_sql'], true, true)",
           $collision, 'sub_create from the tampered n2 to n1 fails on the colliding id');
psql_fails(1, "SELECT spock.sub_create('sub_n1_n2', '" . node_conninfo(2) . "', " .
              "ARRAY['default', 'default_insert_only', 'ddl_sql'], true, true)",
           $collision, 'sub_create from n1 to the tampered n2 fails on the colliding id');

note('nothing of the failed attempts remains');

is(scalar_query(1, "SELECT count(*) FROM spock.node"), '1', 'n1 catalog unchanged');
is(scalar_query(2, "SELECT count(*) FROM spock.node"), '1', 'n2 catalog unchanged');
is(scalar_query(1, "SELECT count(*) FROM spock.subscription"), '0', 'no subscription row on n1');
is(scalar_query(2, "SELECT count(*) FROM spock.subscription"), '0', 'no subscription row on n2');
is(scalar_query(1, "SELECT count(*) FROM public.collision"), '1', 'n1 still has its row');
is(scalar_query(2, "SELECT count(*) FROM pg_tables WHERE schemaname = 'public' AND tablename = 'collision'"),
   '0', 'structure sync never ran on n2');

# Undo the tampering so that teardown can drop the nodes.
psql_or_bail(2, "BEGIN; SET LOCAL session_replication_role = replica; " .
                "UPDATE spock.node SET node_id = $id_n2 WHERE node_id = $id_n1; " .
                "UPDATE spock.local_node SET node_id = $id_n2 WHERE node_id = $id_n1; COMMIT");

destroy_cluster('teardown');
done_testing();
