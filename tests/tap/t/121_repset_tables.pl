#!/usr/bin/env perl
#
# 121_repset_tables.pl - tables in replication sets: add, show, sync, add_all, remove
#
# tier: pr
#
# repset_add_table() puts a table into a set, optionally with a column list,
# a row filter and an initial data copy; repset_add_all_tables() adds every
# eligible table of some schemas; repset_show_table() reports a table's
# membership details; repset_remove_table() takes a table out again.  With
# a subscriber attached to the set the test asserts the catalog rows and
# views after each call and, more to the point, what then reaches the
# subscriber: all rows of a plain member, only the listed columns and the
# filtered rows of a member with filters, the existing rows of a member
# added with synchronize_data, rows of tables collected by add_all, and
# nothing once a table is removed; plus the refusals for tables that
# cannot be replicated and for bad filters.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster
                 psql psql_or_bail psql_fails scalar_query query_rows sub_create
                 wait_for_row wait_for_table_count poll_query_until sync_nodes);

create_cluster(2, 'two-node cluster, DDL replication off',
               extra_conf => "spock.enable_ddl_replication = off\nspock.include_ddl_repset = off");

for my $n (1, 2) {
    psql_or_bail($n, "CREATE TABLE public.plain (id int PRIMARY KEY, v text); " .
                     "CREATE TABLE public.filtered (id int PRIMARY KEY, v text, secret text); " .
                     "CREATE TABLE public.preloaded (id int PRIMARY KEY, v text); " .
                     "CREATE SCHEMA bulk; " .
                     "CREATE TABLE bulk.with_pk (id int PRIMARY KEY, v text); " .
                     "CREATE TABLE bulk.no_pk (id int, v text); " .
                     "CREATE TABLE public.no_pk (id int); " .
                     "CREATE UNLOGGED TABLE public.unlogged (id int PRIMARY KEY)");
}
psql_or_bail(1, "SELECT spock.repset_create('rs')");
sub_create(2, 'sub_n2_n1', 1, repsets => ['rs'], sync_structure => 0, sync_data => 0);

sub members {
    return scalar_query(1,
        "SELECT coalesce(string_agg(set_reloid::text, ',' ORDER BY set_reloid::text), '') " .
        "FROM spock.replication_set_table t JOIN spock.replication_set s ON s.set_id = t.set_id " .
        "WHERE s.set_name = 'rs'");
}

note('repset_add_table');

is(scalar_query(1, "SELECT spock.repset_add_table('rs', 'public.plain')"), 't',
   'repset_add_table returns true');
is(members(), 'plain', 'the table is a member of the set');
is(scalar_query(1, "SELECT set_name FROM spock.tables WHERE relname = 'plain'"), 'rs',
   'spock.tables shows the membership');
is(scalar_query(1, "SELECT format('%s|%s|%s|%s|%s', nspname, relname, coalesce(att_list::text, 'all'), " .
                   "has_row_filter, relkind) FROM spock.repset_show_table('public.plain', ARRAY['rs'])"),
   'public|plain|{id,v}|f|r', 'repset_show_table reports a plain member: every column, no filter');
psql_or_bail(1, "INSERT INTO public.plain VALUES (1, 'one')");
ok(wait_for_row(2, 'public.plain', 'id = 1'), 'rows of the member replicate');

psql_fails(1, "SELECT spock.repset_add_table('rs', 'public.plain')", qr/duplicate key|already/,
           'adding a table twice is refused');
psql_fails(1, "SELECT spock.repset_add_table('nope', 'public.plain')", qr/replication set nope not found/,
           'adding to an unknown set is refused');
psql_fails(1, "SELECT spock.repset_add_table('rs', 'public.no_pk')", qr/cannot be added to replication set/,
           'a table without replica identity is refused by a set that replicates updates');
psql_fails(1, "SELECT spock.repset_add_table('rs', 'public.unlogged')", qr/UNLOGGED and TEMP tables cannot be replicated/,
           'an unlogged table is refused');

note('column list and row filter');

psql_fails(1, "SELECT spock.repset_add_table('rs', 'public.filtered', columns := ARRAY['v'])",
           qr/REPLICA IDENTITY columns must be replicated/,
           'a column list that leaves out the key is refused');
psql_fails(1, "SELECT spock.repset_add_table('rs', 'public.filtered', columns := ARRAY['id', 'nope'])",
           qr/does not have column nope/, 'an unknown column is refused');
psql_fails(1, "SELECT spock.repset_add_table('rs', 'public.filtered', row_filter := 'nope > 1')",
           qr/column "nope" does not exist|invalid row_filter/i, 'a row filter on an unknown column is refused');
is(scalar_query(1, "SELECT spock.repset_add_table('rs', 'public.filtered', columns := ARRAY['id', 'v'], " .
                   "row_filter := 'id > 10')"), 't', 'a column list and a row filter are accepted');
is(scalar_query(1, "SELECT format('%s|%s', att_list, has_row_filter) " .
                   "FROM spock.repset_show_table('public.filtered', ARRAY['rs'])"),
   '{id,v}|t', 'repset_show_table reports the column list and the filter');
psql_or_bail(1, "INSERT INTO public.filtered VALUES (5, 'low', 's5'), (11, 'high', 's11')");
ok(wait_for_row(2, 'public.filtered', 'id = 11'), 'the row passing the filter arrives');
is(scalar_query(2, "SELECT format('%s|%s|%s', id, v, coalesce(secret, 'NULL')) FROM public.filtered"),
   '11|high|NULL', 'without the column left out of the list');
ok(sync_nodes(1, 2), 'the subscriber caught up');
is(scalar_query(2, "SELECT count(*) FROM public.filtered WHERE id = 5"), '0',
   'the row failing the filter never arrived');

note('synchronize_data copies the existing rows');

psql_or_bail(1, "INSERT INTO public.preloaded VALUES (1, 'a'), (2, 'b'), (3, 'c')");
is(scalar_query(1, "SELECT spock.repset_add_table('rs', 'public.preloaded', true)"), 't',
   'repset_add_table with synchronize_data returns true');
ok(wait_for_table_count(2, 'public.preloaded', 3, 60), 'the existing rows were copied to the subscriber');
ok(poll_query_until(2, "SELECT status IN ('synchronized', 'replicating') " .
                       "FROM spock.sub_show_table('sub_n2_n1', 'public.preloaded')", 't'),
   'sub_show_table reports the table as synced');
psql_or_bail(1, "INSERT INTO public.preloaded VALUES (4, 'd')");
ok(wait_for_row(2, 'public.preloaded', 'id = 4'), 'later rows replicate');

note('repset_add_all_tables');

my ($rc, $out, $err) = psql(1, "SELECT spock.repset_add_all_tables('rs', ARRAY['bulk'])");
is($rc, 0, 'repset_add_all_tables succeeds');
is($out, 't', 'and returns true');
like($err, qr/skipping table bulk\.no_pk for replication set rs/, 'it warns about the table it could not add');
is(members(), 'bulk.with_pk,filtered,plain,preloaded', 'the eligible table of the schema is a member');
psql_or_bail(1, "INSERT INTO bulk.with_pk VALUES (1, 'bulk')");
ok(wait_for_row(2, 'bulk.with_pk', 'id = 1'), 'rows of the collected table replicate');
psql_fails(1, "SELECT spock.repset_add_all_tables('rs', ARRAY['nosuch'])", qr/schema "nosuch" does not exist/,
           'an unknown schema is an error');

note('repset_remove_table');

is(scalar_query(1, "SELECT spock.repset_remove_table('rs', 'public.plain')"), 't',
   'repset_remove_table returns true');
is(members(), 'bulk.with_pk,filtered,preloaded', 'the table is no longer a member');
psql_or_bail(1, "INSERT INTO public.plain VALUES (2, 'two')");
ok(sync_nodes(1, 2), 'the subscriber caught up');
is(scalar_query(2, "SELECT count(*) FROM public.plain"), '1', 'rows of the removed table no longer arrive');
psql_fails(1, "SELECT spock.repset_remove_table('rs', 'public.plain')", qr/not found/,
           'removing a table that is not a member is refused');
is(scalar_query(1, "SELECT table_count FROM spock.replication_set_status WHERE set_name = 'rs'"), '3',
   'replication_set_status counts the remaining members');

destroy_cluster('teardown');
done_testing();
