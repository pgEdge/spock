#!/usr/bin/env perl
#
# 204_sync_table_request_transaction.pl - table sync requests queued by the provider
#
# tier: pr
#
# A table added to a replication set with synchronize_data reaches the
# subscriber as a queued table sync request.  The apply worker records the
# table as pending synchronization and starts a sync worker that copies it.
# The same provider transaction may go on to change the table: those
# changes arrive after the request, and the apply worker has to see the
# table's new state by then and skip them, because the sync worker brings
# the table's contents, while still starting the sync worker.  Losing the
# state left the table unsynchronized for good.  The test drives one
# provider and one subscriber: a request on its own, a request followed by
# changes in the same transaction, and a request for a table that already
# replicated, placed after an unrelated request and after the table's own
# changes in the transaction.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster sub_create psql_or_bail
                 scalar_query sync_nodes poll_query_until wait_for_sub_status
                 log_offset log_since);

create_cluster(2, 'two-node cluster');

for my $node (1, 2) {
    psql_or_bail($node, "CREATE TABLE ts_tab0 (id int PRIMARY KEY, v text)");
    psql_or_bail($node, "CREATE TABLE ts_tab (id int PRIMARY KEY, v text)");
    psql_or_bail($node, "CREATE TABLE ts_tab2 (id int PRIMARY KEY, v text)");
    psql_or_bail($node, "CREATE TABLE ts_tab3 (id int PRIMARY KEY)");
}

# The cluster adds a new table to the default set by itself; take them out
# so that adding them below is the event under test.
psql_or_bail(1, "SELECT spock.repset_remove_table('default', '$_')")
    for qw(ts_tab0 ts_tab ts_tab3);

sub_create(2, 'sub_n2_n1', 1, sync_structure => 0, sync_data => 0);

sub table_status {
    my ($table) = @_;
    return "SELECT sync_status FROM spock.local_sync_status " .
           "WHERE sync_relname = '$table'";
}

note('a request on its own');
psql_or_bail(1, "INSERT INTO ts_tab0 VALUES (1, 'before')");
psql_or_bail(1, "SELECT spock.repset_add_table('default', 'ts_tab0', true)");
ok(poll_query_until(2, table_status('ts_tab0'), 'r', 120),
   'the table added with synchronize_data is synchronized');
is(scalar_query(2, "SELECT string_agg(id || ':' || v, ',' ORDER BY id) FROM ts_tab0"),
   '1:before', 'the table holds the provider row');

note('a request followed by changes in the same transaction');
psql_or_bail(1, "BEGIN;
    INSERT INTO ts_tab VALUES (1, 'before');
    SELECT spock.repset_add_table('default', 'ts_tab', true);
    INSERT INTO ts_tab VALUES (2, 'after');
    COMMIT");
ok(poll_query_until(2, table_status('ts_tab'), 'r', 120),
   'the table is synchronized');
is(scalar_query(2, "SELECT string_agg(id || ':' || v, ',' ORDER BY id) FROM ts_tab"),
   '1:before,2:after', 'the table holds both rows');
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating'),
   'the subscription is still replicating');
psql_or_bail(1, "INSERT INTO ts_tab VALUES (3, 'later')");
ok(sync_nodes(1, 2), 'the subscriber has applied what followed');
is(scalar_query(2, "SELECT count(*) FROM ts_tab WHERE id = 3"), '1',
   'a later insert replicates');

note('a request for a table that already replicates');
# The table is added to another set with a data copy after an unrelated
# request has marked a synchronization as pending and after the table's own
# changes were applied.  Changes made to it after its request must still be
# skipped.
my $offset = log_offset(2);
psql_or_bail(1, "BEGIN;
    SELECT spock.repset_add_table('default', 'ts_tab3', true);
    INSERT INTO ts_tab2 VALUES (1, 'before');
    DELETE FROM ts_tab2 WHERE id = 1;
    SELECT spock.repset_add_table('default_insert_only', 'ts_tab2', true);
    INSERT INTO ts_tab2 VALUES (2, 'after');
    COMMIT");
ok(poll_query_until(2, table_status('ts_tab2'), 'r', 120),
   'the table that already replicated is synchronized');
is(scalar_query(2, "SELECT string_agg(id || ':' || v, ',' ORDER BY id) FROM ts_tab2"),
   '2:after', 'the synchronized table holds the provider data');
like(log_since(2, $offset), qr/skipping change to public\.ts_tab2 /,
     'a change after the request is skipped although the table was judged before');
ok(poll_query_until(2, table_status('ts_tab3'), 'r', 120),
   'the unrelated request is served as well');

destroy_cluster('teardown');
done_testing();
