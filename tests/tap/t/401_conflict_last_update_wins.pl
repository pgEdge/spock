#!/usr/bin/env perl
#
# 401_conflict_last_update_wins.pl - last_update_wins resolution of insert,
#                                    update and delete conflicts
#
# tier: pr
#
# Under spock.conflict_resolution = last_update_wins the apply worker
# compares the commit timestamp of the local row with that of the incoming
# change: the newer write wins, whichever node made it.  n2 subscribes to
# n1.  For each of insert_exists, update_origin_differs and delete the test
# drives the conflict in both orders: the remote change made later than the
# local one (remote wins) and, by disabling the subscription so that an
# older remote change arrives after a newer local one, the remote change
# made earlier (local wins).  It asserts the surviving row and the
# "CONFLICT: ... Resolution: ..." line on n2.
#
# The last section guards the frozen-row regression: VACUUM (FREEZE) sets
# HEAP_XMIN_FROZEN but keeps the original xid in the header, and
# get_tuple_origin() used to read the frozen xmin, lose the local commit
# timestamp and let any older remote update overwrite the row.  The
# resolver must read the raw xmin and keep the newer local row.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster sub_create psql_or_bail
                 scalar_query sync_nodes wait_for_sub_status
                 log_offset log_since);

create_cluster(2, 'two-node cluster');

# Autovacuum stays away from the table so the test controls freezing.
psql_or_bail(1, "CREATE TABLE lww (id int PRIMARY KEY, val text) WITH (autovacuum_enabled = false)");
psql_or_bail(2, "CREATE TABLE lww (id int PRIMARY KEY, val text) WITH (autovacuum_enabled = false)");
sub_create(2, 'sub_n2_n1', 1, repsets => ['default'],
           sync_structure => 0, sync_data => 0);

# Hold the subscription so that n1's change is older than n2's but arrives
# later.  $older runs on n1 first, $newer on n2 afterwards.
sub hold_back {
    my ($older, $newer) = @_;
    psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1')");
    wait_for_sub_status(2, 'sub_n2_n1', 'disabled')
        or BAIL_OUT('sub_n2_n1 did not stop');
    psql_or_bail(1, $older);
    psql_or_bail(2, $newer);
    psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1')");
    wait_for_sub_status(2, 'sub_n2_n1', 'replicating')
        or BAIL_OUT('sub_n2_n1 did not resume');
}

sub val { return scalar_query(2, "SELECT val FROM lww WHERE id = $_[0]") }

note('no conflict without a local change');

my $off = log_offset(2);
psql_or_bail(1, "INSERT INTO lww VALUES (1, 'one'), (2, 'two'), (3, 'three'), (4, 'four')");
psql_or_bail(1, "UPDATE lww SET val = 'one-updated' WHERE id = 1");
ok(sync_nodes(1, 2), 'rows replicated to n2');
is(val(1), 'one-updated', 'a replicated update lands without a local change');
unlike(log_since(2, $off), qr/CONFLICT:/, 'no conflict is reported for plain replication');

note('insert conflicts');

$off = log_offset(2);
psql_or_bail(2, "INSERT INTO lww VALUES (10, 'local')");
psql_or_bail(1, "INSERT INTO lww VALUES (10, 'remote')");
ok(sync_nodes(1, 2), 'the newer remote insert has been applied');
is(val(10), 'remote', 'insert_exists: the newer remote row replaces the local row');
like(log_since(2, $off), qr/CONFLICT: remote insert_exists on relation public\.lww \(local index lww_pkey\)\. Resolution: apply_remote\./,
     'insert_exists with the remote row newer is logged as apply_remote');

$off = log_offset(2);
hold_back("INSERT INTO lww VALUES (11, 'remote')", "INSERT INTO lww VALUES (11, 'local')");
ok(sync_nodes(1, 2), 'the older remote insert has been applied');
is(val(11), 'local', 'insert_exists: the newer local row survives an older remote insert');
like(log_since(2, $off), qr/CONFLICT: remote insert_exists on relation public\.lww \(local index lww_pkey\)\. Resolution: keep_local\./,
     'insert_exists with the local row newer is logged as keep_local');

note('update conflicts');

$off = log_offset(2);
psql_or_bail(2, "UPDATE lww SET val = 'local' WHERE id = 2");
psql_or_bail(1, "UPDATE lww SET val = 'remote' WHERE id = 2");
ok(sync_nodes(1, 2), 'the newer remote update has been applied');
is(val(2), 'remote', 'update: the newer remote update replaces the local update');
unlike(log_since(2, $off), qr/CONFLICT:.*Resolution: keep_local/,
       'a remote update that wins is not reported as keep_local');

$off = log_offset(2);
hold_back("UPDATE lww SET val = 'remote' WHERE id = 3", "UPDATE lww SET val = 'local' WHERE id = 3");
ok(sync_nodes(1, 2), 'the older remote update has been applied');
is(val(3), 'local', 'update: the newer local update survives an older remote update');
like(log_since(2, $off), qr/CONFLICT: remote update_origin_differs on relation public\.lww \(local index lww_pkey\)\. Resolution: keep_local\./,
     'an older remote update is logged as update_origin_differs keep_local');

note('delete conflicts');

psql_or_bail(2, "UPDATE lww SET val = 'local' WHERE id = 4");
psql_or_bail(1, "DELETE FROM lww WHERE id = 4");
ok(sync_nodes(1, 2), 'the newer remote delete has been applied');
is(scalar_query(2, "SELECT count(*) FROM lww WHERE id = 4"), '0',
   'delete: a newer remote delete removes a locally updated row');

$off = log_offset(2);
hold_back("DELETE FROM lww WHERE id = 10", "UPDATE lww SET val = 'kept' WHERE id = 10");
ok(sync_nodes(1, 2), 'the older remote delete has been applied');
is(val(10), 'kept', 'delete_exists: the newer local update survives an older remote delete');
like(log_since(2, $off), qr/CONFLICT: remote delete_exists on relation public\.lww replica identity index lww_pkey \(newer tuple found\)\. Resolution: skip\./,
     'an older remote delete is logged as delete_exists skip');

note('frozen local row');

# The older remote update is held back while n2 updates and then freezes
# the row.  Once relfrozenxid has moved past the row's xmin every older xid
# in the table has been frozen, while the header keeps the real xid.
psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1')");
wait_for_sub_status(2, 'sub_n2_n1', 'disabled') or BAIL_OUT('sub_n2_n1 did not stop');
psql_or_bail(1, "UPDATE lww SET val = 'remote' WHERE id = 1");
psql_or_bail(2, "UPDATE lww SET val = 'local' WHERE id = 1");

# A concurrent snapshot can hold the freeze horizon back; retry until the
# row reads as frozen.
my $frozen = 0;
for (1 .. 30) {
    psql_or_bail(2, "VACUUM (FREEZE) lww");
    if (scalar_query(2, "SELECT age(t.xmin) > age(c.relfrozenxid) FROM lww t, pg_class c " .
                         "WHERE t.id = 1 AND c.oid = 'lww'::regclass") eq 't') { $frozen = 1; last }
    sleep(1);    # VACUUM blocks on nothing we can poll; the horizon moves with time
}
ok($frozen, 'the local row is frozen after VACUUM (FREEZE)');

$off = log_offset(2);
psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1')");
wait_for_sub_status(2, 'sub_n2_n1', 'replicating') or BAIL_OUT('sub_n2_n1 did not resume');
ok(sync_nodes(1, 2), 'the older remote update has been applied to the frozen row');
is(val(1), 'local', 'the newer frozen local row survives an older remote update');
like(log_since(2, $off), qr/CONFLICT: remote update_origin_differs on relation public\.lww.*Resolution: keep_local\./,
     'the frozen row conflict is resolved as keep_local');

destroy_cluster('teardown');
done_testing();
