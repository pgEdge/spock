#!/usr/bin/env perl
#
# 706_zodan_add_node_lolor.pl - add_node with lolor large objects in the replication sets
#
# tier: weekly
#
# When the source cluster replicates the lolor tables (lolor.pg_largeobject
# and lolor.pg_largeobject_metadata, in the default replication set),
# spock.add_node() must reject a new node that lacks the lolor extension
# (the data sync would fail) and one whose lolor tables already hold data,
# accept a new node with lolor installed and empty, copy the large object
# data in the initial sync, stream large objects created after the join,
# and leave the lolor tables in the new node's own default set so that
# large objects created there replicate back.  After that the cluster drops
# lolor on each node, which must stay node-local together with its cleanup
# (lolor.disable() renames ~40 pg_catalog functions through SPI), recreates
# it, migrates the native large objects back on every node, and replicates
# a new large object again.
#
# CREATE and DROP EXTENSION lolor are node-local (the lolor row in
# spock.reserved_object has replicate_ddl = false), so they are run on each
# node rather than arriving through DDL replication.  Needs the lolor
# extension; ensure_lolor() clones and builds it when it is not installed.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(ensure_lolor create_cluster cross_wire destroy_cluster
                 psql psql_ok psql_or_bail scalar_query node_conninfo
                 zodan_load zodan_add_node poll_query_until wait_for_row);

plan skip_all => 'lolor extension unavailable (clone or build failed)'
    unless ensure_lolor();

create_cluster(3, 'three instances with lolor preloaded: n1 and n2 a cluster, n3 blank');
cross_wire(2, ['n1', 'n2'], 'n1 and n2 replicate to each other');
zodan_load(3, blank => 1);

# The queued DDL message is a bare JSON string ("SET search_path ...;
# <stmt>"), not an object, so #>> '{}' is how the statement text comes out.
my $queued = "message #>> '{}'";

sub lo_count {
    my ($node, $hex) = @_;
    return "SELECT count(*) FROM lolor.pg_largeobject WHERE encode(data, 'hex') = '$hex'";
}

sub sync_status_diag {
    my ($node) = @_;
    my ($rc, $out) = psql($node,
        "SELECT sync_kind, sync_subid, sync_nspname, sync_relname, sync_status, sync_statuslsn "
        . "FROM spock.local_sync_status ORDER BY 2,3,4");
    diag("n$node local_sync_status:\n$out");
}

# ---------------------------------------------------------------------------
note('lolor on the source cluster');
# ---------------------------------------------------------------------------

for my $node (1, 2) {
    psql_ok($node, "CREATE EXTENSION lolor", "lolor installed on n$node");
}
is(scalar_query(1, "SELECT count(*) FROM spock.queue WHERE $queued ILIKE '%CREATE EXTENSION%lolor%'"),
   '0', 'CREATE EXTENSION lolor was not queued for replication');
for my $node (1, 2) {
    psql_ok($node, "SELECT spock.repset_add_table('default', 'lolor.pg_largeobject'); "
                 . "SELECT spock.repset_add_table('default', 'lolor.pg_largeobject_metadata')",
            "the lolor tables are in the default replication set on n$node");
}
psql_ok(1, "SET lolor.node = 1; SELECT lo_from_bytea(0, '\\xdeadbeefcafe')", 'a large object is created on n1');
ok(poll_query_until(2, lo_count(2, 'deadbeefcafe'), '1'), 'the large object replicates from n1 to n2');

# ---------------------------------------------------------------------------
note('add_node refuses a node without lolor or with lolor data');
# ---------------------------------------------------------------------------

my ($rc, $out, $err) = zodan_add_node(3, 1);
isnt($rc, 0, 'add_node is refused while n3 lacks the lolor extension');
like($err, qr/does not have the lolor extension installed/, 'the error asks for CREATE EXTENSION lolor');

psql_ok(3, "CREATE EXTENSION lolor", 'lolor installed on n3');
psql_ok(3, "SET lolor.node = 3; SELECT lo_from_bytea(0, '\\x0bad0bad')", 'a large object exists on n3 before the join');
($rc, $out, $err) = zodan_add_node(3, 1);
isnt($rc, 0, 'add_node is refused while n3 holds large object data');
like($err, qr/pre-existing large object data/, 'the error names the pre-existing large object data');

($rc, $out, $err) = psql(3, "CALL spock.health_check('n1', '" . node_conninfo(1)
    . "', 'n3', '" . node_conninfo(3) . "', 'pre', false)");
like($err, qr/FAIL: Destination database has pre-existing large object data/,
     'health_check pre flags the pre-existing large object data');

# ---------------------------------------------------------------------------
note('the join copies the large objects');
# ---------------------------------------------------------------------------

psql_ok(3, "DELETE FROM lolor.pg_largeobject; DELETE FROM lolor.pg_largeobject_metadata",
        'the large object data on n3 is cleared');
($rc, $out, $err) = zodan_add_node(3, 1);
is($rc, 0, 'add_node succeeds with lolor installed and empty') or diag($err);
ok(poll_query_until(3, lo_count(3, 'deadbeefcafe'), '1'), 'the existing large object was copied to n3');
ok(poll_query_until(3, "SELECT count(*) FROM lolor.pg_largeobject_metadata", '1'),
   'the large object metadata was copied to n3');

psql_ok(1, "SET lolor.node = 1; SELECT lo_from_bytea(0, '\\xfeedface')", 'a large object is created on n1 after the join');
ok(poll_query_until(3, lo_count(3, 'feedface'), '1'), 'the large object created after the join streams to n3');

# ---------------------------------------------------------------------------
note('large objects created on the new node replicate back');
# ---------------------------------------------------------------------------

# Outbound rides on n3's own sets.  AutoDDL never sees the lolor tables:
# they are left out of the structure dump (reserved_object.exclude_from_dump)
# and arrive through CREATE EXTENSION, during which autoddl_can_proceed()
# returns false.  So they reach n3's default set only because add_node
# mirrors the source's sets.
for my $tbl ('pg_largeobject', 'pg_largeobject_metadata') {
    is(scalar_query(3, "SELECT set_name FROM spock.tables WHERE nspname = 'lolor' AND relname = '$tbl'"),
       'default', "lolor.$tbl is in the default replication set of n3");
}
psql_ok(3, "SET lolor.node = 3; SELECT lo_from_bytea(0, '\\xc0ffee')", 'a large object is created on n3');
for my $node (1, 2) {
    ok(poll_query_until($node, lo_count($node, 'c0ffee'), '1'), "the large object from n3 replicates to n$node");
    ok(poll_query_until($node,
        "SELECT count(*) FROM lolor.pg_largeobject_metadata m JOIN lolor.pg_largeobject l ON l.loid = m.oid "
        . "WHERE encode(l.data, 'hex') = 'c0ffee'", '1'),
       "its metadata replicates to n$node");
}

# ---------------------------------------------------------------------------
note('DROP EXTENSION lolor stays node-local, and so does its cleanup');
# ---------------------------------------------------------------------------

# spock.allow_ddl_from_functions is on deliberately: with it off, DDL from
# a function is never a replication candidate and the check below would
# pass without exercising the guard.  The fence table shows the peers are
# still applying after the drop.
psql_ok(1, "CREATE TABLE public.fence (id int PRIMARY KEY, v text)", 'a fence table is created on n1');
for my $node (2, 3) {
    ok(poll_query_until($node, "SELECT count(*) FROM pg_tables WHERE tablename = 'fence'", '1'),
       "the fence table reached n$node");
}

psql_ok(1, "SET spock.allow_ddl_from_functions = on; DROP EXTENSION lolor", 'lolor dropped on n1');
is(scalar_query(1, "SELECT count(*) FROM spock.queue WHERE $queued ILIKE '%ALTER FUNCTION%RENAME%'"),
   '0', "lolor.disable()'s ALTER FUNCTION ... RENAME statements were not queued")
    or diag("queued DDL was:\n" . (psql(1, "SELECT message #>> '{}' FROM spock.queue ORDER BY queued_at"))[1]);
is(scalar_query(1, "SELECT count(*) FROM spock.queue WHERE $queued ILIKE '%DROP EXTENSION%lolor%'"),
   '0', 'the DROP EXTENSION itself was not queued');

psql_ok(1, "INSERT INTO public.fence VALUES (1, 'after-drop')", 'a fence row is inserted on n1 after the drop');
for my $node (2, 3) {
    ok(wait_for_row($node, 'public.fence', "id = 1"), "the fence row reached n$node, so apply did not stall");
    is(scalar_query($node, "SELECT count(*) FROM pg_extension WHERE extname = 'lolor'"), '1',
       "lolor is still installed on n$node: the drop stayed on n1");
}

for my $node (2, 3) {
    psql_ok($node, "SET spock.allow_ddl_from_functions = on; DROP EXTENSION lolor", "lolor dropped on n$node");
    is(scalar_query($node, "SELECT count(*) FROM pg_extension WHERE extname = 'lolor'"), '0', "lolor is gone on n$node");
    # disable() renames lo_open_orig back to lo_open.
    is(scalar_query($node, "SELECT count(*) FROM pg_proc WHERE proname = 'lo_open_orig'"), '0',
       "n$node ran its lolor cleanup: native lo_open restored");
    is(scalar_query($node, "SELECT count(*) FROM pg_proc WHERE proname = 'lo_open'"), '1',
       "n$node has exactly one lo_open, the native one");
    is(scalar_query($node, "SELECT count(*) FROM spock.queue WHERE $queued ILIKE '%ALTER FUNCTION%RENAME%' "
                         . "OR $queued ILIKE '%DROP EXTENSION%lolor%'"),
       '0', "nothing from the drop on n$node was queued");
}
psql_ok(1, "INSERT INTO public.fence VALUES (2, 'after-all-drops')", 'a fence row is inserted on n1 after every drop');
for my $node (2, 3) {
    ok(wait_for_row($node, 'public.fence', "id = 2"), "the fence row reached n$node after every drop");
}

# ---------------------------------------------------------------------------
note('lolor recreated: migration back and replication again');
# ---------------------------------------------------------------------------

# The drop moved every large object into pg_catalog on every node.  Create
# the extension again, pull the native large objects back into lolor
# storage on each node with lolor.migrate_from_native(), add the lolor
# tables back to the default set, and check that a new large object
# replicates.
#
# repset_add_table runs with synchronize_data => false: every node already
# holds the same rows after migrate_from_native(), and the table sync that
# synchronize_data => true triggers is a plain COPY into the local table
# with no truncate.  It fails on the primary key, the subscription records
# the sync as failed, and the apply worker then silently skips every later
# change to that table on that subscription.
for my $node (1, 2, 3) {
    psql_ok($node, "CREATE EXTENSION lolor", "lolor recreated on n$node");
}

# Both halves of the round trip are lolor's large object migration, which
# arrived after the newest released lolor that ensure_lolor() builds, so
# check it only where lolor carries it.
my $have_lo_migration = scalar_query(1,
    "SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace "
    . "WHERE n.nspname = 'lolor' AND p.proname = 'migrate_from_native'") eq '1';
SKIP: {
    skip 'lolor has no migrate_from_native(): large object migration postdates this lolor', 6
        unless $have_lo_migration;
    for my $node (1, 2, 3) {
        is(scalar_query($node, "SELECT count(*) FROM pg_catalog.pg_largeobject_metadata"), '3',
           "n$node holds the 3 large objects natively after the drop");
        is(scalar_query($node, "SELECT lolor.migrate_from_native()"), '3',
           "n$node migrated its 3 native large objects back into lolor");
    }
}

# Only after every node has migrated: once a table is back in a set, rows
# written to it replicate, and the migration must stay local to each node.
for my $node (1, 2, 3) {
    for my $tbl ('pg_largeobject', 'pg_largeobject_metadata') {
        psql_ok($node, "SELECT spock.repset_add_table('default', 'lolor.$tbl', false)",
                "lolor.$tbl is back in the default replication set on n$node");
    }
}
psql_ok(1, "SET lolor.node = 1; SELECT lo_from_bytea(0, '\\xabad1dea')", 'a large object is created on n1 after lolor was recreated');
for my $node (2, 3) {
    ok(poll_query_until($node, lo_count($node, 'abad1dea'), '1'),
       "the large object created after the recreate replicates to n$node")
        or sync_status_diag($node);
}
# Guards the synchronize_data => false above: a failed table sync is the
# first sign that someone put it back to true.
for my $node (1, 2, 3) {
    is(scalar_query($node, "SELECT count(*) FROM spock.local_sync_status WHERE sync_status = 'f'"), '0',
       "n$node has no failed table sync") or sync_status_diag($node);
}
my $expected_los = $have_lo_migration ? '4' : '1';
for my $node (1, 2, 3) {
    is(scalar_query($node, "SELECT count(*) FROM lolor.pg_largeobject_metadata"), $expected_los,
       "n$node holds " . ($have_lo_migration ? 'the 3 migrated large objects plus the new one' : 'the new large object'));
}

destroy_cluster('teardown');
done_testing();
