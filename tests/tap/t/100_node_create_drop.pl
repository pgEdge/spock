#!/usr/bin/env perl
#
# 100_node_create_drop.pl - spock.node_create() and spock.node_drop()
#
# tier: pr
#
# A spock node is the local database's identity in a cluster: node_create()
# registers it with a name, a dsn and optional location/country/info, makes
# its default interface and the three predefined replication sets, and
# records it in spock.local_node.  node_drop() takes all of that away again.
# This test drives both on a two-node cluster: what node_create() leaves in
# the catalogs and in node_info(), what a subscriber learns about its
# provider, which drops are refused while a node is in use (subscriptions,
# an active slot) and that a dropped node can be created again.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster node_conninfo
                 psql_fails scalar_query query_rows poll_query_until
                 sub_create sub_drop);

create_cluster(2, 'two nodes without spock nodes', no_spock_nodes => 1);

my $dsn1 = node_conninfo(1);
my $dsn2 = node_conninfo(2);
# scalar_query() strips all whitespace from what it returns.
(my $dsn1_packed = $dsn1) =~ s/\s+//g;

note('before node_create');

psql_fails(1, "SELECT * FROM spock.node_info()", qr/node not found/,
           'node_info() fails while the database has no spock node');
psql_fails(2, "SELECT spock.sub_create('sub_n2_n1', '$dsn1')",
           qr/local spock node not found/,
           'sub_create fails while the database has no spock node');

note('node_create');

my $id1 = scalar_query(1,
    "SELECT spock.node_create('n1', '$dsn1', 'rack-1', 'US', '{\"tiebreaker\": 1}')");
like($id1, qr/^\d+$/, 'node_create returns the node id');

is(scalar_query(1, "SELECT node_name || '|' || location || '|' || country || '|' " .
                   "|| (info->>'tiebreaker') FROM spock.node WHERE node_id = $id1"),
   'n1|rack-1|US|1', 'spock.node holds the name, location, country and info');
is(scalar_query(1, "SELECT if_name || '|' || if_dsn FROM spock.node_interface " .
                   "WHERE if_nodeid = $id1"),
   "n1|$dsn1_packed", 'the default interface is named after the node and carries its dsn');
is(scalar_query(1, "SELECT count(*) FROM spock.local_node ln JOIN spock.node_interface i " .
                   "ON i.if_id = ln.node_local_interface WHERE ln.node_id = $id1"),
   '1', 'spock.local_node points at the node and its default interface');

my @repsets = query_rows(1,
    "SELECT set_name, replicate_insert, replicate_update, replicate_delete, " .
    "replicate_truncate FROM spock.replication_set WHERE set_nodeid = $id1 ORDER BY set_name");
is_deeply(\@repsets,
          [ [ 'ddl_sql', 't', 'f', 'f', 'f' ],
            [ 'default', 't', 't', 't', 't' ],
            [ 'default_insert_only', 't', 'f', 'f', 't' ] ],
          'node_create makes default, default_insert_only and ddl_sql with their flags');

is(scalar_query(1, "SELECT node_id || '|' || node_name || '|' || dbname || '|' || " .
                   "location || '|' || country || '|' || (info->>'tiebreaker') " .
                   "FROM spock.node_info()"),
   "$id1|n1|regression|rack-1|US|1", 'node_info() reports the local node');

psql_fails(1, "SELECT spock.node_create('n1_again', '$dsn1')",
           qr/already configured as spock node/,
           'a second node_create in the same database is refused');
is(scalar_query(1, "SELECT spock.node_create(NULL, '$dsn1') IS NULL"), 't',
   'node_create with a NULL name returns NULL');
is(scalar_query(1, "SELECT count(*) FROM spock.node"), '1',
   'neither refused call added a node row');

my $id2 = scalar_query(2, "SELECT spock.node_create('n2', '$dsn2')");
is(scalar_query(2, "SELECT location IS NULL AND country IS NULL AND info IS NULL " .
                   "FROM spock.node WHERE node_id = $id2"),
   't', 'location, country and info default to NULL');

note('what a subscriber records about its provider');

sub_create(2, 'sub_n2_n1', 1);

is(scalar_query(2, "SELECT node_name || '|' || location || '|' || country || '|' " .
                   "|| (info->>'tiebreaker') FROM spock.node WHERE node_id = $id1"),
   'n1|rack-1|US|1', 'sub_create copies the provider node row, metadata included');
is(scalar_query(2, "SELECT if_dsn FROM spock.node_interface WHERE if_nodeid = $id1 " .
                   "AND if_name = 'n1'"),
   $dsn1_packed, 'the provider interface on the subscriber carries the provider dsn');
is(scalar_query(1, "SELECT count(*) FROM spock.node"), '1',
   'the provider keeps no row for its subscriber');

note('node_drop refused while the node is in use');

psql_fails(2, "SELECT spock.node_drop('n2')", qr/still has subscriptions/,
           'node_drop refuses the local node while it has a subscription');
psql_fails(2, "SELECT spock.node_drop('n1')", qr/still has subscriptions/,
           'node_drop refuses a provider row a subscription uses');
psql_fails(1, "SELECT spock.node_drop('n1')",
           qr/replication slots for the node are still active/,
           'node_drop refuses the provider while a subscriber holds its slot');
is(scalar_query(1, "SELECT count(*) FROM spock.node WHERE node_id = $id1"), '1',
   'the refused drop left the node row in place');
psql_fails(1, "SELECT spock.node_drop('nope')", qr/node nope not found/,
           'node_drop of an unknown node is an error');
is(scalar_query(1, "SELECT spock.node_drop('nope', true)"), 'f',
   'node_drop with ifexists returns false for an unknown node');

note('node_drop once the subscription is gone');

sub_drop(2, 'sub_n2_n1');
is(scalar_query(2, "SELECT count(*) FROM spock.node"), '1',
   'dropping the last subscription to a provider removes its node row');
ok(poll_query_until(1, "SELECT count(*) FROM pg_replication_slots", '0'),
   'the subscription slot is gone from the provider');

is(scalar_query(1, "SELECT spock.node_drop('n1')"), 't',
   'node_drop returns true once nothing uses the node');
is(scalar_query(1, "SELECT (SELECT count(*) FROM spock.node) || '|' || " .
                   "(SELECT count(*) FROM spock.local_node) || '|' || " .
                   "(SELECT count(*) FROM spock.node_interface) || '|' || " .
                   "(SELECT count(*) FROM spock.replication_set)"),
   '0|0|0|0', 'node_drop removes the node, local_node, interfaces and replication sets');
psql_fails(1, "SELECT * FROM spock.node_info()", qr/node not found/,
           'node_info() fails again after node_drop');

is(scalar_query(1, "SELECT spock.node_create('n1', '$dsn1')"), $id1,
   'the node can be created again and gets the same id for the same name');

destroy_cluster('teardown');
done_testing();
