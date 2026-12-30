#!/usr/bin/env perl
#
# 405_conflict_guc_log_origin_change.pl - the spock.log_origin_change GUC on a
#                                         subscriber seeded with pg_dump/pg_restore
#
# tier: pr
#
# A remote UPDATE or DELETE that hits a row last written by another origin
# is normal replication, not a conflict to resolve, but an operator may
# want it logged.  spock.log_origin_change decides when: none never logs,
# remote_only_differs logs only when the local row came from another
# remote origin (never a locally written row), and since_sub_creation logs
# every origin change of a row written after the subscription was created.
# Rows loaded with pg_dump/pg_restore before the subscription existed carry
# no origin and a commit timestamp older than the subscription, so a
# subscriber seeded that way must not report an origin change for every
# first update of restored data.
#
# n1 is dumped and restored into n2; n2 subscribes to n1 and to a third
# node n3 that holds copies of some rows.  The test checks the defaults,
# that restored data matches and predates the subscription, then each mode
# for UPDATE and DELETE, the origin named in the log line, and finally
# that the subscription creation time still gates the logging after the
# subscriber restarts.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster sub_create set_guc
                 psql_fails psql_or_bail scalar_query sync_nodes
                 restart_node wait_for_sub_status system_or_bail
                 scratch_dir pg_bin node_port
                 log_offset log_since);

create_cluster(3, 'three-node cluster');

note('defaults');

is(scalar_query(2, "SHOW spock.log_origin_change"), 'none',
   'spock.log_origin_change defaults to none');
is(scalar_query(2, "SELECT enumvals::text FROM pg_settings WHERE name = 'spock.log_origin_change'"),
   '{none,remote_only_differs,since_sub_creation}',
   'spock.log_origin_change offers none, remote_only_differs and since_sub_creation');
psql_fails(2, "SET spock.log_origin_change = 'always'",
           qr/invalid value for parameter "spock.log_origin_change"/,
           'spock.log_origin_change rejects an unknown value');

note('seed n2 from a dump of n1');

psql_or_bail(1, "CREATE TABLE origin_t (id int PRIMARY KEY, val text)");
psql_or_bail(1, "INSERT INTO origin_t SELECT g, 'row-' || g FROM generate_series(1, 12) g");
psql_or_bail(1, "SELECT spock.repset_create('origin_n1'); SELECT spock.repset_add_table('origin_n1', 'origin_t')");

my $dump = scratch_dir('dumps') . '/origin_t.dump';
system_or_bail(pg_bin() . '/pg_dump', '-p', node_port(1), '-U', 'regression', '-d', 'regression',
               '-t', 'origin_t', '-Fc', '-f', $dump);
system_or_bail(pg_bin() . '/pg_restore', '-p', node_port(2), '-U', 'regression', '-d', 'regression', $dump);
my $checksum = "SELECT md5(string_agg(id || ':' || val, ',' ORDER BY id)) FROM origin_t";
is(scalar_query(2, $checksum), scalar_query(1, $checksum),
   'the restored table on n2 matches n1');

# n3 holds its own copies of two rows for the remote_only_differs case.
psql_or_bail(3, "CREATE TABLE origin_t (id int PRIMARY KEY, val text)");
psql_or_bail(3, "INSERT INTO origin_t VALUES (8, 'row-8'), (9, 'row-9')");
psql_or_bail(3, "SELECT spock.repset_create('origin_n3'); SELECT spock.repset_add_table('origin_n3', 'origin_t')");

sub_create(2, 'sub_n2_n1', 1, repsets => ['origin_n1'], sync_structure => 0, sync_data => 0);
sub_create(2, 'sub_n2_n3', 3, repsets => ['origin_n3'], sync_structure => 0, sync_data => 0);
is(scalar_query(2,
       "SELECT bool_and(pg_xact_commit_timestamp(t.xmin) < s.sub_created_at) " .
       "FROM origin_t t, spock.subscription s WHERE s.sub_name = 'sub_n2_n1'"),
   't', 'every restored row predates the subscription');
# The origin recorded for a replicated row is the provider's spock node id.
my $n3_origin = scalar_query(3, "SELECT node_id FROM spock.node WHERE node_name = 'n3'");

my $update_line = qr/CONFLICT: remote update_origin_differs on relation public\.origin_t \(local index origin_t_pkey\)\. Resolution: apply_remote\./;
my $delete_line = qr/CONFLICT: remote delete_origin_differs on relation public\.origin_t replica identity index origin_t_pkey \(origin differs\)\. Resolution: apply_remote\./;

# Apply $sql on $node and return n2's log written while it replicated.
sub log_of {
    my ($node, $sql) = @_;
    my $off = log_offset(2);
    psql_or_bail($node, $sql);
    sync_nodes($node, 2) or BAIL_OUT("n2 did not catch up with n$node");
    return log_since(2, $off);
}
sub val { return scalar_query(2, "SELECT val FROM origin_t WHERE id = $_[0]") }

note('none');

psql_or_bail(2, "UPDATE origin_t SET val = 'local-1' WHERE id = 1");
my $log = log_of(1, "UPDATE origin_t SET val = 'n1-1' WHERE id = 1");
is(val(1), 'n1-1', 'the update over a locally written row is applied');
unlike($log, qr/CONFLICT:/, 'none logs no update origin change');
psql_or_bail(2, "UPDATE origin_t SET val = 'local-2' WHERE id = 2");
$log = log_of(1, "DELETE FROM origin_t WHERE id = 2");
is(scalar_query(2, "SELECT count(*) FROM origin_t WHERE id = 2"), '0',
   'the delete of a locally written row is applied');
unlike($log, qr/CONFLICT:/, 'none logs no delete origin change');

note('since_sub_creation');

set_guc(2, 'spock.log_origin_change', 'since_sub_creation');
$log = log_of(1, "UPDATE origin_t SET val = 'n1-3' WHERE id = 3");
is(val(3), 'n1-3', 'the first update of a restored row is applied');
unlike($log, qr/CONFLICT:/, 'since_sub_creation does not log the first update of a restored row');
$log = log_of(1, "DELETE FROM origin_t WHERE id = 4");
is(scalar_query(2, "SELECT count(*) FROM origin_t WHERE id = 4"), '0',
   'the delete of a restored row is applied');
unlike($log, qr/CONFLICT:/, 'since_sub_creation does not log the delete of a restored row');

psql_or_bail(2, "UPDATE origin_t SET val = 'local-5' WHERE id = 5");
$log = log_of(1, "UPDATE origin_t SET val = 'n1-5' WHERE id = 5");
is(val(5), 'n1-5', 'the update over a row written after subscription is applied');
like($log, qr/$update_line[^\n]*\n[^\n]*DETAIL:[^\n]*origin=local/,
     'since_sub_creation logs the update origin change of a locally written row as origin=local');
psql_or_bail(2, "UPDATE origin_t SET val = 'local-6' WHERE id = 6");
$log = log_of(1, "DELETE FROM origin_t WHERE id = 6");
is(scalar_query(2, "SELECT count(*) FROM origin_t WHERE id = 6"), '0',
   'the delete of a row written after subscription is applied');
like($log, qr/$delete_line[^\n]*\n[^\n]*DETAIL:[^\n]*origin=local/,
     'since_sub_creation logs the delete origin change of a locally written row as origin=local');

$log = log_of(1, "UPDATE origin_t SET val = 'n1-5-again' WHERE id = 5");
is(val(5), 'n1-5-again', 'a second update from the same origin is applied');
unlike($log, qr/CONFLICT:/, 'a row last written by the same origin is not an origin change');

note('remote_only_differs');

set_guc(2, 'spock.log_origin_change', 'remote_only_differs');
psql_or_bail(2, "UPDATE origin_t SET val = 'local-7' WHERE id = 7");
$log = log_of(1, "UPDATE origin_t SET val = 'n1-7' WHERE id = 7");
is(val(7), 'n1-7', 'the update over a locally written row is applied');
unlike($log, qr/CONFLICT:/, 'remote_only_differs does not log a locally written row');

$log = log_of(3, "UPDATE origin_t SET val = 'n3-8' WHERE id = 8");
is(val(8), 'n3-8', 'the row written by n3 reached n2');
$log = log_of(1, "UPDATE origin_t SET val = 'n1-8' WHERE id = 8");
is(val(8), 'n1-8', 'the update over the row written by n3 is applied');
like($log, qr/$update_line[^\n]*\n[^\n]*DETAIL:[^\n]*origin=$n3_origin,/,
     'remote_only_differs logs the update origin change of a row from another remote origin');
log_of(3, "UPDATE origin_t SET val = 'n3-9' WHERE id = 9");
$log = log_of(1, "DELETE FROM origin_t WHERE id = 9");
is(scalar_query(2, "SELECT count(*) FROM origin_t WHERE id = 9"), '0',
   'the delete of the row written by n3 is applied');
like($log, qr/$delete_line[^\n]*\n[^\n]*DETAIL:[^\n]*origin=$n3_origin,/,
     'remote_only_differs logs the delete origin change of a row from another remote origin');

note('subscription creation time after a restart');

set_guc(2, 'spock.log_origin_change', 'since_sub_creation');
restart_node(2);
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating'), 'sub_n2_n1 replicates after the restart');
$log = log_of(1, "UPDATE origin_t SET val = 'n1-10' WHERE id = 10");
is(val(10), 'n1-10', 'the first update of a restored row after the restart is applied');
unlike($log, qr/CONFLICT:/, 'a restored row still predates the subscription after the restart');
psql_or_bail(2, "UPDATE origin_t SET val = 'local-11' WHERE id = 11");
$log = log_of(1, "UPDATE origin_t SET val = 'n1-11' WHERE id = 11");
like($log, qr/$update_line/, 'a row written after the restart is still logged');
is(scalar_query(2, $checksum), scalar_query(1, $checksum),
   'n1 and n2 hold the same rows at the end');

destroy_cluster('teardown');
done_testing();
