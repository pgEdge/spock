#!/usr/bin/env perl
#
# 005_core_replication.pl - row changes flow from a provider to a subscriber
#
# tier: pr
#
# The basic contract of spock: a subscriber that subscribes to a
# replication set receives every INSERT, UPDATE, DELETE and TRUNCATE on the
# tables in that set, and nothing from tables outside it.  The test drives a
# two-node cluster with a custom replication set, asserts each operation
# arrives with the right values, that a table outside the set stays
# unreplicated while the subscription keeps replicating, and that dropping
# the subscription removes it and its slot.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster psql_or_bail scalar_query
                 sub_create sub_drop repset_add_table sync_nodes
                 wait_for_sub_status poll_query_until);

create_cluster(2, 'two-node cluster');

note('replication set and table');
psql_or_bail(1, "SELECT spock.repset_create('custom')");
is(scalar_query(1, "SELECT count(*) FROM spock.replication_set WHERE set_name = 'custom'"), '1',
   'the custom replication set exists on the provider');

my $ddl = "CREATE TABLE public.basic (id int PRIMARY KEY, name text, value int)";
psql_or_bail(1, $ddl);
psql_or_bail(2, $ddl);
# AutoDDL put the table in 'default'; this subscription only follows 'custom'.
psql_or_bail(1, "SELECT spock.repset_remove_table('default', 'basic')");
repset_add_table(1, 'custom', 'basic');
is(scalar_query(1, "SELECT string_agg(set_name, ',') FROM spock.tables WHERE relname = 'basic' AND set_name IS NOT NULL"),
   'custom', 'the table is a member of the custom replication set only');

note('subscription');
sub_create(2, 'sub_n2_n1', 1, repsets => ['custom'], sync_structure => 0, sync_data => 0);
is(scalar_query(2, "SELECT sub_enabled FROM spock.subscription WHERE sub_name = 'sub_n2_n1'"), 't',
   'the subscription is enabled');
is(scalar_query(2, "SELECT status FROM spock.sub_show_status('sub_n2_n1')"), 'replicating',
   'sub_show_status() reports it replicating');
is(scalar_query(2, "SELECT replication_sets FROM spock.subscription_status WHERE subscription_name = 'sub_n2_n1'"),
   '{custom}', 'the subscription follows the custom replication set');

note('insert, update, delete, truncate');
psql_or_bail(1, "INSERT INTO basic VALUES (1, 'one', 100), (2, 'two', 200)");
ok(sync_nodes(1, 2), 'inserts are applied on the subscriber');
is(scalar_query(2, "SELECT string_agg(id || ':' || name || ':' || value, ',' ORDER BY id) FROM basic"),
   '1:one:100,2:two:200', 'both rows arrived with their values');

psql_or_bail(1, "UPDATE basic SET value = 150 WHERE id = 1");
ok(sync_nodes(1, 2), 'the update is applied on the subscriber');
is(scalar_query(2, "SELECT value FROM basic WHERE id = 1"), '150', 'the updated value arrived');

psql_or_bail(1, "DELETE FROM basic WHERE id = 2");
ok(sync_nodes(1, 2), 'the delete is applied on the subscriber');
is(scalar_query(2, "SELECT string_agg(id::text, ',') FROM basic"), '1', 'only the surviving row remains');

psql_or_bail(1, "INSERT INTO basic VALUES (3, 'three', 300)");
psql_or_bail(1, "TRUNCATE basic");
ok(sync_nodes(1, 2), 'the truncate is applied on the subscriber');
is(scalar_query(2, "SELECT count(*) FROM basic"), '0', 'the subscriber table is empty after the truncate');

note('a table outside the replication set');
# AutoDDL puts a new table with a primary key in 'default', which this
# subscription does not follow, so neither the table nor its rows arrive.
psql_or_bail(1, "CREATE TABLE public.outside (id int PRIMARY KEY, v text)");
psql_or_bail(1, "INSERT INTO outside VALUES (1, 'stays on n1')");
ok(sync_nodes(1, 2), 'the subscriber caught up with the provider');
is(scalar_query(2, "SELECT count(*) FROM pg_tables WHERE tablename = 'outside'"), '0',
   'a table outside the subscribed replication set does not reach the subscriber');
is(scalar_query(2, "SELECT status FROM spock.sub_show_status('sub_n2_n1')"), 'replicating',
   'the subscription keeps replicating past changes it does not follow');
psql_or_bail(1, "INSERT INTO basic VALUES (4, 'four', 400)");
ok(sync_nodes(1, 2), 'later changes in the subscribed set still arrive');
is(scalar_query(2, "SELECT name FROM basic WHERE id = 4"), 'four', 'the row inserted afterwards is present');

note('dropping the subscription');
my $slot = scalar_query(2, "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n2_n1'");
is(scalar_query(1, "SELECT active FROM pg_replication_slots WHERE slot_name = '$slot'"), 't',
   'the provider slot is active while the subscription runs');
sub_drop(2, 'sub_n2_n1');
is(scalar_query(2, "SELECT count(*) FROM spock.subscription WHERE sub_name = 'sub_n2_n1'"), '0',
   'the subscription is gone from the catalog');
ok(poll_query_until(1, "SELECT count(*) = 0 FROM pg_replication_slots WHERE slot_name = '$slot'"),
   'the provider slot is dropped with the subscription');
psql_or_bail(1, "INSERT INTO basic VALUES (5, 'five', 500)");
is(scalar_query(2, "SELECT count(*) FROM basic WHERE id = 5"), '0',
   'nothing replicates once the subscription is dropped');

destroy_cluster('teardown');
done_testing();
