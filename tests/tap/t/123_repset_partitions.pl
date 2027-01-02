#!/usr/bin/env perl
#
# 123_repset_partitions.pl - partitioned tables in replication sets
#
# tier: pr
#
# repset_add_table() on a partitioned table adds the parent and, unless
# include_partitions is false, every partition; repset_add_partition() adds
# the partitions (or one named partition) that joined later, with the
# parent's or a given row filter; repset_remove_partition() takes partitions
# out again; repset_remove_table() with include_partitions takes the parent
# and all partitions out.  With a subscriber on the set the test asserts
# the membership rows after each call and whether rows inserted into each
# partition reach the subscriber.  The walsender keeps the membership it
# read for a partition when it first saw it; removing every partition at
# once does not refresh that copy, so that case is checked after the
# subscription reconnects.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster
                 psql_or_bail psql_fails scalar_query sub_create
                 apply_worker_pid wait_for_apply_worker_restart wait_for_row sync_nodes);

create_cluster(2, 'two-node cluster, DDL replication off',
               extra_conf => "spock.enable_ddl_replication = off\nspock.include_ddl_repset = off");

my $ddl = "CREATE TABLE public.part (id int PRIMARY KEY, v text) PARTITION BY RANGE (id); " .
          "CREATE TABLE public.part_1 PARTITION OF public.part FOR VALUES FROM (0) TO (100); " .
          "CREATE TABLE public.part_2 PARTITION OF public.part FOR VALUES FROM (100) TO (200); " .
          "CREATE TABLE public.flat (id int PRIMARY KEY)";
psql_or_bail($_, $ddl) for 1, 2;
psql_or_bail(1, "SELECT spock.repset_create('rs_part')");
sub_create(2, 'sub_n2_n1', 1, repsets => ['rs_part'], sync_structure => 0, sync_data => 0);

sub members {
    return scalar_query(1,
        "SELECT coalesce(string_agg(set_reloid::text, ',' ORDER BY set_reloid::text), '') " .
        "FROM spock.replication_set_table t JOIN spock.replication_set s ON s.set_id = t.set_id " .
        "WHERE s.set_name = 'rs_part'");
}

# Insert a row on the provider, let the subscriber catch up, and tell
# whether the row arrived.
sub replicates {
    my ($id) = @_;
    psql_or_bail(1, "INSERT INTO public.part VALUES ($id, 'r')");
    sync_nodes(1, 2) or die 'subscriber did not catch up';
    return scalar_query(2, "SELECT count(*) FROM public.part WHERE id = $id");
}

note('repset_add_table on a partitioned table');

is(scalar_query(1, "SELECT spock.repset_add_table('rs_part', 'public.part')"), 't',
   'repset_add_table accepts a partitioned table');
is(members(), 'part,part_1,part_2', 'the parent and both partitions are members');
is(scalar_query(1, "SELECT format('%s|%s', relkind, relispartition) " .
                   "FROM spock.repset_show_table('public.part_1', ARRAY['rs_part'])"),
   'r|t', 'repset_show_table marks a partition as such');
is(replicates(1), '1', 'a row in the first partition replicates');
is(replicates(150), '1', 'a row in the second partition replicates');

note('a partition added later');

psql_or_bail($_, "CREATE TABLE public.part_3 PARTITION OF public.part FOR VALUES FROM (200) TO (300)")
    for 1, 2;
is(replicates(250), '0', 'a row in a partition that is not a member does not replicate');
is(scalar_query(1, "SELECT spock.repset_add_partition('public.part')"), '1',
   'repset_add_partition adds the one missing partition');
is(members(), 'part,part_1,part_2,part_3', 'the new partition is a member');
is(replicates(251), '1', 'rows in it replicate now');
is(scalar_query(1, "SELECT spock.repset_add_partition('public.part')"), '0',
   'a second call finds nothing to add');

psql_or_bail($_, "CREATE TABLE public.part_4 PARTITION OF public.part FOR VALUES FROM (300) TO (400); " .
                 "CREATE TABLE public.part_5 PARTITION OF public.part FOR VALUES FROM (400) TO (500)")
    for 1, 2;
is(scalar_query(1, "SELECT spock.repset_add_partition('public.part', 'public.part_4')"), '1',
   'repset_add_partition can add one named partition');
is(members(), 'part,part_1,part_2,part_3,part_4', 'only the named partition was added');
is(replicates(350), '1', 'rows in the named partition replicate');
is(replicates(450), '0', 'rows in the partition left out do not');

note('repset_remove_partition');

is(scalar_query(1, "SELECT spock.repset_remove_partition('public.part', 'public.part_3')"), '1',
   'repset_remove_partition removes one named partition');
is(replicates(252), '0', 'rows in the removed partition no longer replicate');
is(scalar_query(1, "SELECT spock.repset_remove_partition('public.part')"), '5',
   'repset_remove_partition without a partition goes over every partition');
is(members(), 'part', 'only the parent is left');
my $pid = apply_worker_pid(2, 'sub_n2_n1');
psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1', true); SELECT spock.sub_enable('sub_n2_n1', true)");
like(wait_for_apply_worker_restart(2, 'sub_n2_n1', $pid), qr/^\d+$/, 'the subscription reconnected');
is(replicates(2), '0', 'nothing replicates with only the parent in the set');

note('add all partitions with a row filter');

is(scalar_query(1, "SELECT spock.repset_add_partition('public.part', NULL, 'id % 2 = 0')"), '5',
   'repset_add_partition adds every partition with the given row filter');
is(scalar_query(1, "SELECT has_row_filter FROM spock.repset_show_table('public.part_2', ARRAY['rs_part'])"),
   't', 'the partitions carry the row filter');
is(replicates(102), '1', 'a row passing the filter replicates');
is(replicates(103), '0', 'a row failing the filter does not');

note('plain tables and removal of the whole table');

is(scalar_query(1, "SELECT spock.repset_add_partition('public.flat')"), '0',
   'repset_add_partition on a table that is not partitioned does nothing');
psql_fails(1, "SELECT spock.repset_add_partition(NULL)", qr/parent table cannot be NULL/,
           'a NULL parent is refused');
is(scalar_query(1, "SELECT spock.repset_remove_table('rs_part', 'public.part')"), 't',
   'repset_remove_table on the parent returns true');
is(members(), '', 'the parent and every partition are gone from the set');
is(scalar_query(1, "SELECT spock.repset_add_table('rs_part', 'public.part', include_partitions := false)"),
   't', 'repset_add_table with include_partitions false');
is(members(), 'part', 'adds the parent only');

destroy_cluster('teardown');
done_testing();
