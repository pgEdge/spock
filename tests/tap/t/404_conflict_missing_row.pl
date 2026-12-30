#!/usr/bin/env perl
#
# 404_conflict_missing_row.pl - remote delete and update of a row the
#                               subscriber does not have
#
# tier: pr
#
# A remote DELETE whose row is missing on the subscriber is a resolved
# conflict (delete_missing): it is skipped, logged, counted and recorded in
# spock.resolutions, and replication goes on.  A remote UPDATE whose row is
# missing (update_missing) cannot be resolved: the apply worker raises an
# error, the conflict is counted and the failed change goes to
# spock.exception_log, and what happens to the rest of the transaction and
# to the subscription follows spock.exception_behaviour.  n2 subscribes to
# n1.  The test drives both cases, checks the log line, the counters and the
# records, then the three exception behaviours for update_missing:
# transdiscard drops the whole transaction, discard drops only the failed
# change, and sub_disable stops the subscription until the row is restored
# and the subscription re-enabled.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(pg_major create_cluster destroy_cluster sub_create set_guc
                 psql_or_bail scalar_query sync_nodes poll_query_until
                 wait_for_sub_status wait_for_exception_log
                 log_offset wait_for_log log_since);

create_cluster(2, 'two-node cluster');

psql_or_bail(1, "CREATE TABLE miss_t (id int PRIMARY KEY, val text)");
psql_or_bail(2, "CREATE TABLE miss_t (id int PRIMARY KEY, val text)");
sub_create(2, 'sub_n2_n1', 1, repsets => ['default'],
           sync_structure => 0, sync_data => 0);
set_guc(2, 'spock.save_resolutions', 'on');
my $sub_id = scalar_query(2, "SELECT sub_id FROM spock.subscription WHERE sub_name = 'sub_n2_n1'");
psql_or_bail(2, "SELECT spock.reset_subscription_stats($sub_id)");

sub counter {
    my ($name) = @_;
    return scalar_query(2, "SELECT $name FROM spock.get_subscription_stats($sub_id)");
}
# The per-subscription conflict counters exist on PostgreSQL 18 and later.
sub counted {
    my ($name, $value, $label) = @_;
    SKIP: {
        skip "conflict counters need PostgreSQL 18: $label", 1 if pg_major() < 18;
        ok(poll_query_until(2, "SELECT $name FROM spock.get_subscription_stats($sub_id)", $value), $label);
    }
}
sub n2_count {
    my ($where) = @_;
    return scalar_query(2, "SELECT count(*) FROM miss_t WHERE $where");
}

psql_or_bail(1, "INSERT INTO miss_t SELECT g, 'row-' || g FROM generate_series(1, 6) g");
ok(sync_nodes(1, 2), 'six rows replicated to n2');

note('delete of a missing row');

my $off = log_offset(2);
psql_or_bail(2, "DELETE FROM miss_t WHERE id = 1");
psql_or_bail(1, "DELETE FROM miss_t WHERE id = 1");
ok(sync_nodes(1, 2), 'the delete of the missing row has been applied');
ok(wait_for_log(2, qr/CONFLICT: remote delete_missing on relation public\.miss_t replica identity index miss_t_pkey \(tuple not found\)\. Resolution: skip\./, $off),
   'delete_missing is logged as skip');
is(n2_count('id = 1'), '0', 'the row stays absent');
counted('confl_delete_missing', '1', 'delete_missing is counted');
is(scalar_query(2, "SELECT conflict_resolution FROM spock.resolutions WHERE conflict_type = 'delete_missing'"),
   'skip', 'delete_missing is recorded in spock.resolutions as skip');
is(scalar_query(2, "SELECT count(*) FROM spock.exception_log"), '0',
   'delete_missing is not an exception');
psql_or_bail(1, "INSERT INTO miss_t VALUES (1, 'row-1-again')");
ok(sync_nodes(1, 2), 'a later insert of the same key has been applied');
is(scalar_query(2, "SELECT val FROM miss_t WHERE id = 1"), 'row-1-again',
   'the key can be inserted again after the skipped delete');

note('update of a missing row with transdiscard');

set_guc(2, 'spock.exception_behaviour', 'transdiscard');
$off = log_offset(2);
psql_or_bail(2, "DELETE FROM miss_t WHERE id = 2");
psql_or_bail(1, "BEGIN; UPDATE miss_t SET val = 'updated' WHERE id = 2; INSERT INTO miss_t VALUES (20, 'with-update'); COMMIT");
ok(wait_for_exception_log(2, "table_name = 'miss_t' AND operation = 'UPDATE' AND local_tup IS NULL " .
                             "AND remote_new_tup @> '[{\"attname\": \"id\", \"value\": 2}]' " .
                             "AND error_message LIKE '%did not find row to be updated%'"),
   'update_missing is logged in spock.exception_log with the remote tuple and no local tuple');
ok(wait_for_log(2, qr/logical replication did not find row to be updated in replication target relation \(public\.miss_t\)/, $off),
   'update_missing is reported in the server log');
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating'), 'the subscription keeps replicating under transdiscard');
ok(sync_nodes(1, 2), 'n2 is past the discarded transaction');
is(n2_count('id = 2'), '0', 'the missing row is not created by the update');
is(n2_count('id = 20'), '0', 'transdiscard drops the other change of the transaction too');
ok(wait_for_exception_log(2, "table_name = 'miss_t' AND operation = 'INSERT' " .
                             "AND remote_new_tup @> '[{\"attname\": \"id\", \"value\": 20}]' " .
                             "AND error_message LIKE 'transdiscard: tuple discarded%'"),
   'the dropped insert is logged as discarded with the exception');
counted('confl_update_missing', '1', 'update_missing is counted once');
is(scalar_query(2, "SELECT count(*) FROM spock.resolutions WHERE conflict_type LIKE 'update%'"), '0',
   'update_missing is not recorded in spock.resolutions');

note('update of a missing row with discard');

set_guc(2, 'spock.exception_behaviour', 'discard');
psql_or_bail(2, "DELETE FROM miss_t WHERE id = 3; TRUNCATE spock.exception_log");
psql_or_bail(1, "BEGIN; UPDATE miss_t SET val = 'updated' WHERE id = 3; INSERT INTO miss_t VALUES (30, 'with-update'); COMMIT");
ok(wait_for_exception_log(2, "table_name = 'miss_t' AND operation = 'UPDATE' " .
                             "AND remote_new_tup @> '[{\"attname\": \"id\", \"value\": 3}]'"),
   'the failed update is logged under discard');
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating'), 'the subscription keeps replicating under discard');
ok(sync_nodes(1, 2), 'n2 is past the partly discarded transaction');
is(n2_count('id = 3'), '0', 'the missing row is still not created');
is(n2_count("id = 30 AND val = 'with-update'"), '1', 'discard keeps the other change of the transaction');

note('update of a missing row with sub_disable');

set_guc(2, 'spock.exception_behaviour', 'sub_disable');
psql_or_bail(2, "DELETE FROM miss_t WHERE id = 4");
psql_or_bail(1, "UPDATE miss_t SET val = 'updated' WHERE id = 4");
ok(wait_for_sub_status(2, 'sub_n2_n1', 'disabled'), 'sub_disable stops the subscription on update_missing');
is(scalar_query(2, "SELECT sub_enabled FROM spock.subscription WHERE sub_name = 'sub_n2_n1'"), 'f',
   'the subscription is disabled in the catalog');

# Restoring the row locally lets the replayed update find it; the local row
# is the newer write, so last_update_wins keeps it and the worker moves on.
psql_or_bail(2, "INSERT INTO miss_t VALUES (4, 'restored')");
psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1')");
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating'), 'the subscription replicates again once the row is restored');
ok(sync_nodes(1, 2), 'n2 has replayed the update');
is(scalar_query(2, "SELECT val FROM miss_t WHERE id = 4"), 'restored',
   'the restored local row wins over the older replayed update');
psql_or_bail(1, "INSERT INTO miss_t VALUES (40, 'after')");
ok(sync_nodes(1, 2), 'replication continues after the recovery');
is(n2_count('id = 40'), '1', 'a later insert replicates normally');

destroy_cluster('teardown');
done_testing();
