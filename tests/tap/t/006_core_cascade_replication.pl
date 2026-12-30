#!/usr/bin/env perl
#
# 006_core_cascade_replication.pl - changes cascading through a chain of nodes
#
# tier: pr
#
# A node can be a subscriber of one node and the provider of another.  The
# test wires n1 -> n2 -> n3 with a different replication set on each hop and
# asserts that a row inserted on n1 reaches n2, that n2's own replication
# set only carries what n2 put in it, and that a TRUNCATE on n1 is applied
# on n2 but not on n3, whose copy of the table is outside the second hop's
# set.  Guards the truncate-on-cascade bug where a truncate reached nodes
# whose table was in a different replication set.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster psql_or_bail scalar_query
                 sub_create repset_add_table sync_nodes);

create_cluster(3, 'three-node cluster');

note('one replication set per hop');
psql_or_bail(1, "SELECT spock.repset_create('set_a')");
psql_or_bail(2, "SELECT spock.repset_create('set_b')");

# Tables first, so the subscriptions never have to sync structure.
for my $n (1, 2, 3) {
    psql_or_bail($n, "CREATE TABLE public.a2b (x int PRIMARY KEY)");
}
psql_or_bail(2, "CREATE TABLE public.b2c (x int PRIMARY KEY)");
# n3's copy of b2c starts without a key and gets one through an index built
# concurrently, the way a live system would add it.
psql_or_bail(3, "CREATE TABLE public.b2c (x int)");
psql_or_bail(3, "INSERT INTO b2c VALUES (1), (2)");
psql_or_bail(3, "CREATE UNIQUE INDEX CONCURRENTLY b2c_x_idx ON b2c (x)");
psql_or_bail(3, "DELETE FROM b2c");
psql_or_bail(3, "ALTER TABLE b2c ADD PRIMARY KEY (x)");

# AutoDDL placed every table in 'default'; the hops only follow their own set.
psql_or_bail(1, "SELECT spock.repset_remove_table('default', 'a2b')");
repset_add_table(1, 'set_a', 'a2b');
psql_or_bail(2, "SELECT spock.repset_remove_table('default', 'a2b')");
psql_or_bail(2, "SELECT spock.repset_remove_table('default', 'b2c')");
repset_add_table(2, 'set_b', 'b2c');

sub_create(2, 'sub_a_b', 1, repsets => ['set_a'], sync_structure => 0, sync_data => 0);
sub_create(3, 'sub_b_c', 2, repsets => ['set_b'], sync_structure => 0, sync_data => 0);
is(scalar_query(2, "SELECT status FROM spock.sub_show_status('sub_a_b')"), 'replicating', 'n2 replicates from n1');
is(scalar_query(3, "SELECT status FROM spock.sub_show_status('sub_b_c')"), 'replicating', 'n3 replicates from n2');

note('rows on each hop');
psql_or_bail(1, "INSERT INTO a2b VALUES (1)");
psql_or_bail(2, "INSERT INTO b2c VALUES (1)");
psql_or_bail(3, "INSERT INTO a2b VALUES (1)");
ok(sync_nodes(1, 2), 'n2 caught up with n1');
ok(sync_nodes(2, 3), 'n3 caught up with n2');
is(scalar_query(1, "SELECT string_agg(x::text, ',') FROM a2b"), '1', 'the row is on n1');
is(scalar_query(2, "SELECT string_agg(x::text, ',') FROM a2b"), '1', 'the row from n1 arrived on n2');
is(scalar_query(3, "SELECT string_agg(x::text, ',') FROM b2c"), '1', 'the row from n2 arrived on n3');
is(scalar_query(3, "SELECT string_agg(x::text, ',') FROM a2b"), '1', 'n3 has only its own a2b row');

note('truncate on the first hop');
psql_or_bail(1, "TRUNCATE TABLE a2b");
ok(sync_nodes(1, 2), 'n2 caught up with the truncate');
ok(sync_nodes(2, 3), 'n3 caught up with n2 after the truncate');
is(scalar_query(1, "SELECT count(*) FROM a2b"), '0', 'a2b is empty on n1 after the truncate');
is(scalar_query(2, "SELECT count(*) FROM a2b"), '0', 'the truncate was applied on n2');
is(scalar_query(3, "SELECT string_agg(x::text, ',') FROM a2b"), '1',
   'the truncate did not cascade to n3, whose a2b is not in set_b');
is(scalar_query(3, "SELECT string_agg(x::text, ',') FROM b2c"), '1', 'b2c on n3 is untouched');

is(scalar_query(2, "SELECT status FROM spock.sub_show_status('sub_a_b')"), 'replicating',
   'the first hop still replicates after the truncate');
is(scalar_query(3, "SELECT status FROM spock.sub_show_status('sub_b_c')"), 'replicating',
   'the second hop still replicates after the truncate');

destroy_cluster('teardown');
done_testing();
