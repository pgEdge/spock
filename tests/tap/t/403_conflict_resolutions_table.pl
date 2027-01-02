#!/usr/bin/env perl
#
# 403_conflict_resolutions_table.pl - spock.resolutions, its retention, and
#                                     the per-subscription conflict counters
#
# tier: pr
#
# With spock.save_resolutions on, every resolved conflict is recorded as a
# row of spock.resolutions carrying both tuples, origins, xids, timestamps
# and the resolution taken; spock.resolutions_retention_days and
# spock.cleanup_resolutions() bound how long the rows stay.  Every conflict
# is also counted per subscription in spock.get_subscription_stats() and
# the spock.subscription_stats view.  n2 subscribes to n1.  The test checks
# the defaults, that nothing is recorded while the GUC is off, the exact
# content of an insert_exists and a delete_missing row, that an origin
# change is counted but not recorded, the retention and cleanup rules, and
# then that the records and counters survive a clean restart of the
# subscriber and that counting goes on after a crash.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(pg_major create_cluster destroy_cluster sub_create set_guc reset_guc
                 psql psql_or_bail psql_fails scalar_query sync_nodes
                 poll_query_until restart_node wait_for_sub_status
                 log_offset wait_for_log);

create_cluster(2, 'two-node cluster');

note('defaults');

is(scalar_query(2, "SHOW spock.save_resolutions"), 'off',
   'spock.save_resolutions defaults to off');
is(scalar_query(2, "SHOW spock.resolutions_retention_days"), '100',
   'spock.resolutions_retention_days defaults to 100');
is(scalar_query(2, "SELECT count(*) FROM spock.resolutions"), '0',
   'spock.resolutions starts empty');
is(scalar_query(2, "SELECT spock.cleanup_resolutions()"), '0',
   'cleanup_resolutions() on an empty table deletes nothing');
psql_fails(2, "ALTER SYSTEM SET spock.resolutions_retention_days = -1",
           qr/-1 is outside the valid range/,
           'spock.resolutions_retention_days rejects a negative value');
psql_or_bail(2, "CREATE ROLE plain LOGIN; GRANT USAGE ON SCHEMA spock TO plain");
psql_fails(2, "SET ROLE plain; SELECT spock.cleanup_resolutions()",
           qr/permission denied for function cleanup_resolutions/,
           'cleanup_resolutions() is not granted to ordinary roles');

psql_or_bail(1, "CREATE TABLE res_t (id int PRIMARY KEY, val text)");
psql_or_bail(2, "CREATE TABLE res_t (id int PRIMARY KEY, val text)");
sub_create(2, 'sub_n2_n1', 1, repsets => ['default'],
           sync_structure => 0, sync_data => 0);
my $sub_id = scalar_query(2, "SELECT sub_id FROM spock.subscription WHERE sub_name = 'sub_n2_n1'");
# The apply worker records the provider's spock node id as the origin.
my $n1_id = scalar_query(1, "SELECT node_id FROM spock.node WHERE node_name = 'n1'");
psql_or_bail(2, "SELECT spock.reset_subscription_stats($sub_id)");

sub counter {
    my ($name) = @_;
    return scalar_query(2, "SELECT $name FROM spock.get_subscription_stats($sub_id)");
}
sub wait_counter {
    my ($name, $value) = @_;
    return poll_query_until(2, "SELECT $name FROM spock.get_subscription_stats($sub_id)", $value);
}
# The per-subscription conflict counters exist on PostgreSQL 18 and later;
# everything else in this file holds on every major.
my $have_counters = pg_major() >= 18;
sub counted {
    my ($name, $value, $label) = @_;
    SKIP: {
        skip "conflict counters need PostgreSQL 18: $label", 1 unless $have_counters;
        ok(wait_counter($name, $value), $label);
    }
}
sub resolutions_for {
    my ($where) = @_;
    return scalar_query(2, "SELECT count(*) FROM spock.resolutions WHERE relname = 'public.res_t' AND $where");
}

note('conflict with save_resolutions off');

my $off = log_offset(2);
psql_or_bail(2, "INSERT INTO res_t VALUES (1, 'local')");
psql_or_bail(1, "INSERT INTO res_t VALUES (1, 'remote')");
ok(sync_nodes(1, 2), 'the conflicting insert has been applied');
ok(wait_for_log(2, qr/CONFLICT: remote insert_exists on relation public\.res_t/, $off),
   'the conflict is logged to the server log');
is(scalar_query(2, "SELECT count(*) FROM spock.resolutions"), '0',
   'nothing is recorded in spock.resolutions while save_resolutions is off');
counted('confl_insert_exists', '1', 'the conflict is counted for the subscription regardless of save_resolutions');

note('insert_exists record');

set_guc(2, 'spock.save_resolutions', 'on');
psql_or_bail(2, "INSERT INTO res_t VALUES (2, 'local')");
my $remote_epoch = scalar_query(1,
    "INSERT INTO res_t VALUES (2, 'remote'); SELECT extract(epoch FROM pg_xact_commit_timestamp(xmin))::text FROM res_t WHERE id = 2");
ok(sync_nodes(1, 2), 'the second conflicting insert has been applied');
is(resolutions_for("1 = 1"), '1', 'one resolution is recorded with save_resolutions on');

my $row = scalar_query(2,
    "SELECT node_name || '|' || relname || '|' || idxname || '|' || conflict_type || '|' || conflict_resolution " .
    "|| '|' || local_origin::text || '|' || (local_tuple::jsonb->>'val') || '|' || (local_xid IS NOT NULL)::text " .
    "|| '|' || (local_timestamp IS NOT NULL)::text || '|' || remote_origin::text || '|' || (remote_tuple::jsonb->>'val') " .
    "|| '|' || (remote_xid IS NOT NULL)::text || '|' || (extract(epoch FROM remote_timestamp) = $remote_epoch)::text " .
    "|| '|' || (remote_lsn IS NOT NULL)::text FROM spock.resolutions WHERE relname = 'public.res_t'");
is($row, "n2|public.res_t|res_t_pkey|insert_exists|apply_remote|0|local|true|true|$n1_id|remote|true|true|true",
   'the record names the node, relation, index, type, resolution, both tuples, origins, xids, timestamps and lsn');

note('delete_missing record');

psql_or_bail(2, "DELETE FROM res_t WHERE id = 1");
psql_or_bail(1, "DELETE FROM res_t WHERE id = 1");
ok(sync_nodes(1, 2), 'the delete of a missing row has been applied');
is(resolutions_for("conflict_type = 'delete_missing' AND conflict_resolution = 'skip' " .
                   "AND local_tuple IS NULL AND local_xid IS NULL AND local_timestamp IS NULL " .
                   "AND remote_tuple::jsonb->>'id' = '1'"),
   '1', 'delete_missing is recorded as skip with no local tuple, xid or timestamp');
counted('confl_delete_missing', '1', 'delete_missing is counted');

note('origin change is counted but not recorded');

# An origin change that applies the remote row is reported, and so counted,
# only when spock.log_origin_change asks for it.
set_guc(2, 'spock.log_origin_change', 'since_sub_creation');
psql_or_bail(2, "UPDATE res_t SET val = 'local-update' WHERE id = 2");
psql_or_bail(1, "UPDATE res_t SET val = 'remote-update' WHERE id = 2");
ok(sync_nodes(1, 2), 'the update over a locally changed row has been applied');
is(scalar_query(2, "SELECT val FROM res_t WHERE id = 2"), 'remote-update',
   'the newer remote update wins');
counted('confl_update_origin_differs', '1', 'update_origin_differs is counted');
is(resolutions_for("conflict_type LIKE 'update%'"), '0',
   'an origin change is not recorded in spock.resolutions');
SKIP: {
    skip 'conflict counters need PostgreSQL 18', 1 unless $have_counters;
    is(scalar_query(2, "SELECT confl_insert_exists || '|' || confl_delete_missing || '|' || confl_update_origin_differs " .
                       "FROM spock.subscription_stats WHERE subscription_name = 'sub_n2_n1'"),
       '2|1|1', 'spock.subscription_stats shows the same counters');
}
is(scalar_query(2, "SELECT n_conflict FROM spock.channel_summary_stats WHERE sub_name = 'sub_n2_n1'"),
   '3', 'the channel counter counts the recorded conflicts');

note('retention');

psql_or_bail(2, "UPDATE spock.resolutions SET log_time = now() - interval '60 days' WHERE conflict_type = 'insert_exists'");
is(scalar_query(2, "SELECT spock.cleanup_resolutions()"), '0',
   'cleanup_resolutions() keeps rows younger than the 100-day default');
is(scalar_query(2, "SELECT spock.cleanup_resolutions(30)"), '1',
   'cleanup_resolutions(days) deletes rows older than the given window');
is(resolutions_for("1 = 1"), '1', 'the younger row stays');

set_guc(2, 'spock.resolutions_retention_days', '0');
psql_or_bail(2, "UPDATE spock.resolutions SET log_time = now() - interval '999 days'");
is(scalar_query(2, "SELECT spock.cleanup_resolutions()"), '0',
   'retention 0 disables cleanup_resolutions()');
is(scalar_query(2, "SELECT spock.cleanup_resolutions(0)"), '0',
   'cleanup_resolutions(0) deletes nothing');
is(scalar_query(2, "SELECT spock.cleanup_resolutions(30)"), '1',
   'an explicit window still works with retention 0');
reset_guc(2, 'spock.resolutions_retention_days');

set_guc(2, 'spock.save_resolutions', 'off');
psql_or_bail(2, "INSERT INTO res_t VALUES (3, 'local')");
psql_or_bail(1, "INSERT INTO res_t VALUES (3, 'remote')");
ok(sync_nodes(1, 2), 'a conflict after save_resolutions is switched off has been applied');
is(resolutions_for("1 = 1"), '0', 'switching save_resolutions off stops new records');
set_guc(2, 'spock.save_resolutions', 'on');

note('records and counters across a restart and a crash');

# A clean shutdown writes the cumulative statistics to disk and a start
# reads them back; a crash discards them, after which the apply worker may
# replay its last transaction and count its conflict again.  The counter
# must therefore keep counting from wherever it stands after the crash.

psql_or_bail(2, "INSERT INTO res_t VALUES (4, 'local')");
psql_or_bail(1, "INSERT INTO res_t VALUES (4, 'remote')");
ok(sync_nodes(1, 2), 'a conflict before the restart has been applied');
counted('confl_insert_exists', '4', 'four insert_exists conflicts are counted before the restart');

restart_node(2);
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating'), 'sub_n2_n1 replicates after the clean restart');
is(resolutions_for("remote_tuple::jsonb->>'id' = '4'"), '1', 'the record survives a clean restart');
SKIP: {
    skip 'conflict counters need PostgreSQL 18', 1 unless $have_counters;
    is(counter('confl_insert_exists'), '4', 'the counters survive a clean restart');
}

psql_or_bail(2, "INSERT INTO res_t VALUES (5, 'local')");
psql_or_bail(1, "INSERT INTO res_t VALUES (5, 'remote')");
ok(sync_nodes(1, 2), 'a conflict after the restart has been applied');
counted('confl_insert_exists', '5', 'the counters continue after the restart');

restart_node(2, mode => 'immediate');
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating'), 'sub_n2_n1 replicates after the crash');
ok(sync_nodes(1, 2), 'n2 has caught up with n1 after the crash');
is(resolutions_for("remote_tuple::jsonb->>'id' = '5'"), '1', 'the record survives a crash');
my $after_crash = $have_counters ? counter('confl_insert_exists') : 0;
like($after_crash, qr/^\d+$/, "the counter reads after the crash ($after_crash)");

psql_or_bail(2, "INSERT INTO res_t VALUES (6, 'local')");
psql_or_bail(1, "INSERT INTO res_t VALUES (6, 'remote')");
ok(sync_nodes(1, 2), 'a conflict after the crash has been applied');
counted('confl_insert_exists', $after_crash + 1, 'counting goes on after the crash');
is(scalar_query(2, "SELECT spock.reset_subscription_stats($sub_id)::text"), '',
   'reset_subscription_stats() runs');
SKIP: {
    skip 'conflict counters need PostgreSQL 18', 1 unless $have_counters;
    is(counter('confl_insert_exists'), '0', 'reset_subscription_stats() zeroes the counters');
}

destroy_cluster('teardown');
done_testing();
