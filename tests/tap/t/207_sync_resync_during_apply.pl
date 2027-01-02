#!/usr/bin/env perl
#
# 207_sync_resync_during_apply.pl - resync of a table while a change to it is being applied
#
# tier: daily
#
# spock.sub_resync_table() marks the table as being synchronized and
# truncates it in one transaction.  The apply worker learns of the new
# state through a signal sent at that commit, but keeps a cached list of
# the tables under synchronization.  A remote UPDATE that was already
# being applied when the resync committed met the emptied table, found no
# row to update and, under spock.exception_behaviour = sub_disable,
# disabled the subscription.  The table's contents come from the sync
# worker, so such a change has to be skipped instead.  The test holds the
# apply worker at the injection point 'spock-apply-update-stall', which
# sits before the target relation is opened, runs the resync to completion
# while it waits, releases it, and asserts that the table ends up with the
# provider's data, that no exception was logged and that the subscription
# still replicates: for a plain table, a partitioned table (only the
# parent is synchronized, its partitions replicate under their own names),
# a parent with some partitions outside the set, a parent with a row
# filter and a parent renamed after its partition was applied to.
#
# Needs PostgreSQL's injection_points module, built only with
# --enable-injection-points; the test skips otherwise.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster sub_create psql_or_bail
                 scalar_query sync_nodes poll_query_until wait_for_sub_status
                 log_offset log_since set_guc injection_points_available);

plan skip_all => 'server not built with --enable-injection-points'
    unless injection_points_available();

create_cluster(2, 'two-node cluster');

# The injection point fires in the subscriber's apply worker, so n2 needs
# the module preloaded; that is a postmaster-start GUC.
set_guc(2, 'shared_preload_libraries', 'spock, injection_points', restart => 1);
psql_or_bail(2, "CREATE EXTENSION injection_points");

for my $node (1, 2) {
    psql_or_bail($node, "CREATE TABLE rs_tab (id int PRIMARY KEY, v text)");
    psql_or_bail($node, "INSERT INTO rs_tab SELECT g, 'old' FROM generate_series(1, 3) g");
}

sub_create(2, 'sub_n1_n2', 1, sync_structure => 0, sync_data => 0);

my $point = 'spock-apply-update-stall';

# The injection point reports a wait event named after itself, so the
# worker sitting in it is visible in pg_stat_activity.
sub wait_for_apply_in_injection_point {
    return poll_query_until(2,
        "SELECT count(*) FROM pg_stat_activity " .
        "WHERE application_name LIKE 'spock apply %' AND wait_event = '$point'",
        '1', 60);
}

sub table_status {
    my ($table) = @_;
    return "SELECT sync_status FROM spock.local_sync_status " .
           "WHERE sync_relname = '$table'";
}

# Hold an UPDATE to $leaf at the injection point, resync $parent while it
# waits, then release it and check that the resync completes and the
# subscription survives without logging an exception.
sub resync_with_held_update {
    my ($parent, $leaf, $update, $what) = @_;

    psql_or_bail(2, "SELECT injection_points_attach('$point', 'wait')");
    my $offset = log_offset(2);

    psql_or_bail(1, $update);
    ok(wait_for_apply_in_injection_point(),
       "$what: the apply worker is held before applying the UPDATE");

    # The resync marks the table as being synchronized and truncates it, all
    # committed by the time this returns.
    psql_or_bail(2, "SELECT spock.sub_resync_table('sub_n1_n2', '$parent')");
    is(scalar_query(2, "SELECT count(*) FROM $leaf"), '0',
       "$what: the resync emptied $leaf while the apply worker was held");

    psql_or_bail(2, "SELECT injection_points_detach('$point')");
    psql_or_bail(2, "SELECT injection_points_wakeup('$point')");

    ok(poll_query_until(2, table_status($parent), 'r', 120),
       "$what: the table finished synchronizing");
    ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating'),
       "$what: the subscription is still replicating");
    unlike(log_since(2, $offset), qr/did not find row to be updated/,
           "$what: the held UPDATE did not fail on the emptied table");
    is(scalar_query(2, "SELECT count(*) FROM spock.exception_log"), '0',
       "$what: no exception was logged");
}

sub rows {
    my ($table, $where) = @_;
    $where = $where ? " WHERE $where" : '';
    return scalar_query(2,
        "SELECT string_agg(id || ':' || v, ',' ORDER BY id) FROM $table$where");
}

note('a plain table');
resync_with_held_update('rs_tab', 'rs_tab',
    "UPDATE rs_tab SET v = 'new' WHERE id = 1", 'plain table');
is(rows('rs_tab'), '1:new,2:old,3:old',
   'plain table: the table holds the provider data, including the held UPDATE');
psql_or_bail(1, "UPDATE rs_tab SET v = 'later' WHERE id = 2");
ok(sync_nodes(1, 2), 'plain table: the subscriber applies after the resync');
is(scalar_query(2, "SELECT v FROM rs_tab WHERE id = 2"), 'later',
   'plain table: a later UPDATE still replicates');

note('a partitioned table');
# Only the parent is synchronized, as a whole, while its partitions
# replicate under their own names.  A change held for a partition must be
# skipped when the parent is resynchronized, which empties the partition.
psql_or_bail(1, "CREATE TABLE rs_part (id int PRIMARY KEY, v text) PARTITION BY RANGE (id)");
psql_or_bail(1, "CREATE TABLE rs_part_1 PARTITION OF rs_part FOR VALUES FROM (1) TO (100)");
psql_or_bail(1, "INSERT INTO rs_part SELECT g, 'old' FROM generate_series(1, 3) g");
ok(sync_nodes(1, 2), 'the partitioned table reaches the subscriber');
is(scalar_query(2, "SELECT count(*) FROM rs_part_1"), '3',
   'partitioned table: the partition replicates before the resync');
resync_with_held_update('rs_part', 'rs_part_1',
    "UPDATE rs_part SET v = 'new' WHERE id = 1", 'partitioned table');
is(rows('rs_part'), '1:new,2:old,3:old',
   'partitioned table: the table holds the provider data, including the held UPDATE');

note('partitions partly outside the set');
# The held change is for one of the replicated partitions; the copy of the
# parent brings the rows of all of them.
psql_or_bail(1, "CREATE TABLE rs_multi (id int PRIMARY KEY, v text) PARTITION BY RANGE (id)");
for my $i (1 .. 3) {
    my ($lo, $hi) = ($i * 100 - 99, $i * 100 + 1);
    psql_or_bail(1, "CREATE TABLE rs_multi_$i PARTITION OF rs_multi FOR VALUES FROM ($lo) TO ($hi)");
}
psql_or_bail(1, "SELECT spock.repset_remove_partition('rs_multi', 'rs_multi_3')");
psql_or_bail(1, "INSERT INTO rs_multi SELECT g, 'old' FROM generate_series(1, 300, 50) g");
ok(sync_nodes(1, 2), 'the partly replicated table reaches the subscriber');
is(scalar_query(2, "SELECT (SELECT count(*) FROM rs_multi_1) + (SELECT count(*) FROM rs_multi_2)"),
   '4', 'partial partitions: the replicated partitions receive their rows');
is(scalar_query(2, "SELECT count(*) FROM rs_multi_3"), '0',
   'partial partitions: the partition outside the set receives nothing');
resync_with_held_update('rs_multi', 'rs_multi_1',
    "UPDATE rs_multi SET v = 'new' WHERE id = 1", 'partial partitions');
is(rows('rs_multi', 'id <= 200'), '1:new,51:old,101:old,151:old',
   'partial partitions: the replicated partitions hold the provider data');

note('a parent with a row filter');
psql_or_bail(1, "CREATE TABLE rs_filt (id int PRIMARY KEY, v text) PARTITION BY RANGE (id)");
psql_or_bail(1, "CREATE TABLE rs_filt_1 PARTITION OF rs_filt FOR VALUES FROM (1) TO (101)");
psql_or_bail(1, "CREATE TABLE rs_filt_2 PARTITION OF rs_filt FOR VALUES FROM (101) TO (201)");
psql_or_bail(1, "SELECT spock.repset_remove_table('default', 'rs_filt')");
psql_or_bail(1, "SELECT spock.repset_add_table('default', 'rs_filt', false, NULL, 'id % 2 = 1', true)");
psql_or_bail(1, "INSERT INTO rs_filt SELECT g, 'old' FROM generate_series(1, 6) g " .
                "UNION ALL SELECT g, 'old' FROM generate_series(101, 106) g");
ok(sync_nodes(1, 2), 'the filtered table reaches the subscriber');
is(scalar_query(2, "SELECT count(*) FROM rs_filt"), '6',
   'row filter: only the rows passing the filter are replicated');
resync_with_held_update('rs_filt', 'rs_filt_1',
    "UPDATE rs_filt SET v = 'new' WHERE id = 1", 'row filter');
is(rows('rs_filt'), '1:new,3:old,5:old,101:old,103:old,105:old',
   'row filter: the table holds the filtered provider data');

note('a parent renamed after its partition was applied to');
# The partition's cached mapping predates the rename; the resync names the
# parent by its new name.
psql_or_bail(1, "CREATE TABLE rs_ren (id int PRIMARY KEY, v text) PARTITION BY RANGE (id)");
psql_or_bail(1, "CREATE TABLE rs_ren_1 PARTITION OF rs_ren FOR VALUES FROM (1) TO (101)");
psql_or_bail(1, "INSERT INTO rs_ren SELECT g, 'old' FROM generate_series(1, 3) g");
ok(sync_nodes(1, 2), 'the table to be renamed reaches the subscriber');
is(scalar_query(2, "SELECT count(*) FROM rs_ren_1"), '3',
   'renamed parent: the partition replicates before the rename');
psql_or_bail(1, "ALTER TABLE rs_ren RENAME TO rs_ren2");
ok(sync_nodes(1, 2), 'the rename reaches the subscriber');
is(scalar_query(2, "SELECT to_regclass('rs_ren2') IS NOT NULL"), 't',
   'renamed parent: the subscriber has the new name');
resync_with_held_update('rs_ren2', 'rs_ren_1',
    "UPDATE rs_ren2 SET v = 'new' WHERE id = 1", 'renamed parent');
is(rows('rs_ren2'), '1:new,2:old,3:old',
   'renamed parent: the table holds the provider data');

destroy_cluster('teardown');
done_testing();
