#!/usr/bin/env perl
#
# 052_ddl_reserved_objects.pl - the spock.reserved_object catalog and what it protects
#
# tier: pr
#
# spock.reserved_object is the single source of truth for schemas and
# extensions that spock treats specially: exclude_from_dump keeps them out
# of the structure sync, block_in_repset keeps their tables out of every
# replication set, and replicate_ddl = false keeps their DDL on the node
# that issued it.  Built-in rows (spock, snowflake, lolor, coldfront,
# pgedge_ace, ...) cannot be changed; spock.reserved_object_add() and
# reserved_object_remove() manage the operator's own rows.  Two guards
# derive from it: direct DDL against a built-in, repset-blocked,
# replicated schema (spock, snowflake) is refused while DDL replication is
# on, since nothing legitimate issues it, and DDL for a node-local
# extension is never queued.
#
# The test drives a two-node cluster and asserts, in that order: the
# seeded rows and their flags; that built-in rows reject UPDATE and
# DELETE; the add and remove helpers, their defaults and upsert; that the
# repset check reads the catalog live and evicts a member table once its
# schema is blocked; the DDL guard on the built-in schemas with its
# escape hatch, and the classes it must not catch; that pg_dump and
# pg_restore keep the operator's rows and re-seed the built-ins once; and,
# with a subscription n2 <- n1, that node-local schemas never reach the
# subscriber while ordinary tables do, that an extension's own cleanup DDL
# and node-local extension DDL are not queued, and that CREATE EXTENSION
# CASCADE into a node-local extension is refused.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster node_port pg_bin psql psql_or_bail
                 psql_fails psql_port scalar_query sub_create sync_nodes
                 wait_for_sub_status scratch_dir system_maybe);

create_cluster(2, 'two-node cluster');

sub flags_of {
    my ($name, $kind) = @_;
    return scalar_query(1, "SELECT exclude_from_dump::text || '/' || block_in_repset::text || '/' || replicate_ddl::text || '/' || builtin::text " .
                           "FROM spock.reserved_object WHERE name = '$name' AND kind = '$kind'");
}

sub in_repsets {
    my ($nspname) = @_;
    return scalar_query(1, "SELECT count(*) FROM spock.tables WHERE nspname = '$nspname' AND set_name IS NOT NULL");
}

# ---------------------------------------------------------------------------
# Seeded built-ins
# ---------------------------------------------------------------------------
note('seeded built-ins');
is(scalar_query(1, "SELECT count(*) FROM spock.reserved_object WHERE builtin"), '9', 'nine built-in reserved objects are seeded');
is(flags_of('spock', 'schema'), 'true/true/true/true', 'the spock schema is excluded from the dump, blocked from sets and replicated');
is(flags_of('snowflake', 'schema'), 'true/true/true/true', 'the snowflake schema carries the same flags');
is(flags_of('lolor', 'schema'), 'true/false/true/true', 'the lolor schema is excluded from the dump but its tables may replicate');
is(flags_of('lolor', 'extension'), 'true/false/false/true', 'the lolor extension is node-local: an apply worker cannot create or drop it');
is(flags_of('pgedge_ace', 'schema'), 'true/true/false/true', 'the pgedge_ace schema is node-local and blocked from sets');
is(scalar_query(1, "SELECT string_agg(kind || ':' || exclude_from_dump || block_in_repset || replicate_ddl, ',' ORDER BY kind) " .
                   "FROM spock.reserved_object WHERE name = 'coldfront' AND builtin"),
   'extension:truefalsetrue,schema:truefalsetrue', 'coldfront is excluded from the dump but not blocked from sets');
is(flags_of('spock', 'extension'), 'true/true/true/true', 'the spock extension is replicated');

# coldfront adds its own tables to a replication set; that must keep working.
psql_or_bail(1, "CREATE SCHEMA coldfront; CREATE TABLE coldfront.claims (id bigint PRIMARY KEY)");
psql_or_bail(1, "SELECT spock.repset_create('coldfront_test'); SELECT spock.repset_add_table('coldfront_test', 'coldfront.claims')");
is(scalar_query(1, "SELECT count(*) FROM spock.replication_set_table t JOIN spock.replication_set s USING (set_id) " .
                   "WHERE s.set_name = 'coldfront_test' AND t.set_reloid = 'coldfront.claims'::regclass"),
   '1', 'a table in the coldfront schema can join a replication set');
psql_or_bail(1, "SELECT spock.repset_drop('coldfront_test'); DROP SCHEMA coldfront CASCADE");

# ---------------------------------------------------------------------------
# Built-in rows are protected
# ---------------------------------------------------------------------------
note('built-in rows are protected');
psql_fails(1, "DELETE FROM spock.reserved_object WHERE name = 'spock' AND kind = 'schema'",
           qr/cannot delete built-in reserved object/, 'deleting a built-in row is rejected');
psql_fails(1, "UPDATE spock.reserved_object SET builtin = false WHERE name = 'spock' AND kind = 'schema'",
           qr/cannot update built-in reserved object/, 'clearing the builtin flag is rejected');
psql_fails(1, "UPDATE spock.reserved_object SET block_in_repset = false, replicate_ddl = false, exclude_from_dump = false " .
              "WHERE name = 'spock' AND kind = 'schema'",
           qr/cannot update built-in reserved object/, "updating a built-in row's flags is rejected");
is(flags_of('spock', 'schema'), 'true/true/true/true', 'the spock row is unchanged after the rejected update');
psql_fails(1, "DELETE FROM spock.reserved_object WHERE name = 'pgedge_ace' AND kind = 'schema'",
           qr/cannot delete built-in reserved object/, 'deleting the pgedge_ace row is rejected');
psql_fails(1, "SELECT spock.reserved_object_remove('spock', 'schema')",
           qr/cannot delete built-in reserved object/, 'reserved_object_remove() of a built-in is rejected');
psql_fails(1, "SELECT spock.reserved_object_add('spock', 'schema', p_block_in_repset := false)",
           qr/cannot update built-in reserved object/, 'reserved_object_add() of a built-in is rejected');
is(scalar_query(1, "SELECT count(*) FROM spock.reserved_object WHERE name = 'spock' AND kind = 'schema' AND block_in_repset"),
   '1', 'the spock row survives both');

# ---------------------------------------------------------------------------
# The add and remove helpers
# ---------------------------------------------------------------------------
note('reserved_object_add() and reserved_object_remove()');
psql_or_bail(1, "SELECT spock.reserved_object_add('ace', 'schema')");
is(flags_of('ace', 'schema'), 'true/true/true/false', 'an added schema is excluded, blocked and replicated by default, and not built-in');
psql_or_bail(1, "SELECT spock.reserved_object_add('foo', 'schema', p_replicate_ddl := false)");
is(flags_of('foo', 'schema'), 'true/true/false/false', 'p_replicate_ddl := false is stored');
psql_or_bail(1, "SELECT spock.reserved_object_add('myext', 'extension')");
is(flags_of('myext', 'extension'), 'true/true/true/false', "an added extension's replicate_ddl defaults to true");
psql_or_bail(1, "SELECT spock.reserved_object_add('myext', 'extension', p_replicate_ddl := false)");
is(flags_of('myext', 'extension'), 'true/true/false/false', 'adding the same extension again updates the row in place');
psql_or_bail(1, "SELECT spock.reserved_object_add('myext', 'extension', p_replicate_ddl := NULL)");
is(flags_of('myext', 'extension'), 'true/true/true/false', 'an explicit NULL replicate_ddl is taken as true');
is(scalar_query(1, "SELECT count(*) FROM spock.reserved_object WHERE name = 'myext'"), '1', 'no duplicate row was created');
psql_fails(1, "INSERT INTO spock.reserved_object (name, kind, replicate_ddl) VALUES ('badschema', 'schema', NULL)",
           qr/null value in column "replicate_ddl"/, 'the column itself rejects NULL');

psql_or_bail(1, "SELECT spock.reserved_object_add('tmp_rm', 'schema')");
is(scalar_query(1, "SELECT count(*) FROM spock.reserved_object WHERE name = 'tmp_rm'"), '1', 'the row to remove is present');
psql_or_bail(1, "SELECT spock.reserved_object_remove('tmp_rm', 'schema')");
is(scalar_query(1, "SELECT count(*) FROM spock.reserved_object WHERE name = 'tmp_rm'"), '0', 'reserved_object_remove() drops the row');
is(scalar_query(1, "SELECT string_agg(name, ',' ORDER BY name) FROM spock.reserved_object WHERE NOT builtin"),
   'ace,foo,myext', 'the operator rows are ace, foo and myext');

# ---------------------------------------------------------------------------
# The repset check reads the catalog live
# ---------------------------------------------------------------------------
note('block_in_repset is read live');
# DDL replication off so nothing is auto-placed; the explicit calls below
# are what is under test.
psql_or_bail(1, "SET spock.enable_ddl_replication = off; CREATE SCHEMA ace; CREATE TABLE ace.t (id int PRIMARY KEY); " .
                "CREATE TABLE public.ok (id int PRIMARY KEY)");
psql_or_bail(1, "SELECT spock.repset_add_table('default', 'public.ok')");
is(in_repsets('public'), '1', 'a public table can be added to a replication set');
psql_fails(1, "SELECT spock.repset_add_table('default', 'ace.t')", qr/ignored schema ace/,
           'a table in a blocked schema is refused, naming the schema');
psql_or_bail(1, "SELECT spock.reserved_object_add('ace', 'schema', p_block_in_repset := false)");
psql_or_bail(1, "SELECT spock.repset_add_table('default', 'ace.t')");
is(in_repsets('ace'), '1', 'once unblocked, the same table joins the set without a restart');

psql_or_bail(1, "SET spock.enable_ddl_replication = off; CREATE SCHEMA evict_ns; CREATE TABLE evict_ns.t (id int PRIMARY KEY)");
psql_or_bail(1, "SELECT spock.repset_add_table('default', 'evict_ns.t')");
is(in_repsets('evict_ns'), '1', 'evict_ns.t is a member while its schema is unreserved');
psql_or_bail(1, "SELECT spock.reserved_object_add('evict_ns', 'schema')");
psql_or_bail(1, "ALTER TABLE evict_ns.t ADD COLUMN v text");
is(in_repsets('evict_ns'), '0', 'the next AutoDDL evaluation evicts the table from every set once its schema is blocked');

# ---------------------------------------------------------------------------
# The DDL guard on built-in schemas
# ---------------------------------------------------------------------------
note('the DDL guard on spock and snowflake');
# The snowflake schema belongs to an extension that is not installed here;
# the guard works by name.  Plant the schema and a table with the guard off
# so the statements below have something to aim at.
psql_or_bail(1, "SET spock.enable_ddl_replication = off; CREATE SCHEMA snowflake; " .
                "CREATE TABLE snowflake.guard_seed (id int PRIMARY KEY, v text)");

sub refused {
    my ($sql, $nsp, $label) = @_;
    my ($rc, $out, $err) = psql(1, $sql);
    isnt($rc, 0, "$label is refused");
    like($err, qr/cannot run DDL against schema \Q$nsp\E while DDL replication is enabled/, "$label names the schema");
    like($err, qr/enable_ddl_replication = off/, "$label points at the escape hatch");
}
refused('CREATE TABLE snowflake.t (id int PRIMARY KEY)', 'snowflake', 'CREATE TABLE in snowflake');
refused('CREATE TABLE spock.t (id int PRIMARY KEY)', 'spock', 'CREATE TABLE in spock');
refused('ALTER TABLE snowflake.guard_seed ADD COLUMN extra int', 'snowflake', 'ALTER TABLE');
refused('CREATE INDEX guard_seed_v_idx ON snowflake.guard_seed (v)', 'snowflake', 'CREATE INDEX');
refused('DROP TABLE snowflake.guard_seed', 'snowflake', 'DROP TABLE');
refused('CREATE TABLE snowflake.ctas AS SELECT 1 AS x', 'snowflake', 'CREATE TABLE AS');
refused('CREATE SEQUENCE snowflake.s', 'snowflake', 'CREATE SEQUENCE');
refused('CREATE VIEW snowflake.v AS SELECT 1 AS x', 'snowflake', 'CREATE VIEW');
refused('DROP SCHEMA snowflake CASCADE', 'snowflake', 'DROP SCHEMA');
psql_or_bail(1, 'CREATE TABLE public.mixed_ok (id int PRIMARY KEY)');
refused('DROP TABLE public.mixed_ok, snowflake.guard_seed', 'snowflake', 'a DROP mixing a guarded and an ordinary table');

# The guard runs after execution, so the ERROR rolls the statement back.
is(scalar_query(1, "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace " .
                   "WHERE n.nspname = 'snowflake' AND c.relname IN ('t', 'ctas', 's', 'v', 'guard_seed_v_idx')"),
   '0', 'no refused object was left behind');
is(scalar_query(1, "SELECT count(*) FROM information_schema.columns WHERE table_schema = 'snowflake' " .
                   "AND table_name = 'guard_seed' AND column_name = 'extra'"),
   '0', 'the refused ALTER TABLE left no column behind');
is(scalar_query(1, "SELECT to_regclass('snowflake.guard_seed') IS NOT NULL AND to_regclass('public.mixed_ok') IS NOT NULL"),
   't', 'the refused drops left both tables in place');

note('the escape hatch and the classes the guard must not catch');
psql_or_bail(1, "SET spock.enable_ddl_replication = off; CREATE TABLE snowflake.t (id int PRIMARY KEY)");
is(scalar_query(1, "SELECT to_regclass('snowflake.t') IS NOT NULL"), 't', 'with DDL replication off in the session the CREATE succeeds');
psql_or_bail(1, "SET spock.enable_ddl_replication = off; DROP TABLE snowflake.t");
refused('CREATE TABLE snowflake.t (id int PRIMARY KEY)', 'snowflake', 'in a fresh session the guard');

# pgedge_ace carries block_in_repset too; replicate_ddl = false is what keeps
# it out of the guard.
psql_or_bail(1, "CREATE SCHEMA pgedge_ace");
psql_or_bail(1, "CREATE TABLE pgedge_ace.node_local (id int PRIMARY KEY)");
is(in_repsets('pgedge_ace'), '0', 'a node-local schema is not caught by the guard and its table stays out of every set');
psql_or_bail(1, "CREATE SCHEMA lolor");
pass('a reserved schema that is neither blocked nor node-local is not caught');
psql_or_bail(1, "CREATE TABLE public.guard_control (id int PRIMARY KEY, v text)");
is(scalar_query(1, "SELECT set_name FROM spock.tables WHERE nspname = 'public' AND relname = 'guard_control'"),
   'default', 'ordinary DDL is unaffected and still auto-placed');
psql_or_bail(1, "ALTER EXTENSION spock UPDATE");
pass('ALTER EXTENSION of a guarded schema is unaffected: AutoDDL stays out of extension scripts');

# An operator-reserved schema with the same flag pair is not guarded: the
# guard requires builtin, since creating objects in such a schema is
# legitimate.
psql_or_bail(1, "SELECT spock.reserved_object_add('op_reserved', 'schema')");
is(flags_of('op_reserved', 'schema'), 'true/true/true/false', 'op_reserved carries the guarded flag pair but is not built-in');
psql_or_bail(1, "CREATE SCHEMA op_reserved; CREATE TABLE op_reserved.t (id int PRIMARY KEY)");
is(in_repsets('op_reserved'), '0', 'DDL in an operator-reserved schema is allowed and its table kept out of every set');

# ---------------------------------------------------------------------------
# pg_dump and pg_restore
# ---------------------------------------------------------------------------
note('dump and restore');
# pg_extension_config_dump(..., 'WHERE NOT builtin') dumps only the
# operator's rows; CREATE EXTENSION re-seeds the built-ins on restore.
my $operator_rows = scalar_query(1, "SELECT count(*) FROM spock.reserved_object WHERE NOT builtin");
my $bin  = pg_bin();
my $port = node_port(1);
my $dump = scratch_dir('dumps') . '/reserved.dump';
my $rtdb = 'reserved_roundtrip';
ok(system_maybe("$bin/pg_dump", '-Fc', '-h', '127.0.0.1', '-p', $port, '-U', 'regression', '-d', 'regression', '-f', $dump),
   'pg_dump of the node succeeds');
psql_port($port, "CREATE DATABASE $rtdb", db => 'postgres');
# A whole-database dump also recreates spock's own node and subscription
# objects, which fail in a standalone database, so the restore is not run
# with --exit-on-error; the assertions below are what prove the round trip.
my $restore_rc = system_maybe("$bin/pg_restore", '-h', '127.0.0.1', '-p', $port, '-U', 'regression', '-d', $rtdb, $dump);
note('pg_restore reported errors outside spock.reserved_object') unless $restore_rc;
my $rt = sub { my ($rc, $out) = psql_port($port, $_[0], db => $rtdb); (my $v = $out) =~ s/\s+//g; return $v };
is($rt->("SELECT to_regclass('spock.reserved_object') IS NOT NULL"), 't', 'the restore recreated spock.reserved_object');
is($rt->("SELECT count(*) FROM spock.reserved_object WHERE builtin"), '9', 'the restore re-seeded exactly nine built-in rows');
is($rt->("SELECT count(*) FROM spock.reserved_object WHERE NOT builtin"), $operator_rows,
   "the restore preserved all $operator_rows operator rows");
is($rt->("SELECT replicate_ddl FROM spock.reserved_object WHERE name = 'foo' AND kind = 'schema'"), 'f',
   "the operator row 'foo' kept replicate_ddl = false");
psql_port($port, "DROP DATABASE $rtdb", db => 'postgres');

# ---------------------------------------------------------------------------
# Node-local schemas and a subscriber
# ---------------------------------------------------------------------------
note('node-local schemas never reach the subscriber');
psql_or_bail(1, "CREATE TABLE pgedge_ace.ace_state (id int PRIMARY KEY, v text)");
psql_or_bail(1, "SELECT spock.reserved_object_add('op_local', 'schema')");
psql_or_bail(2, "SELECT spock.reserved_object_add('op_local', 'schema')");
psql_or_bail(1, "CREATE SCHEMA op_local; CREATE TABLE op_local.t (id int PRIMARY KEY, v text)");
is(in_repsets('op_local'), '0', 'op_local.t was not auto-placed');
psql_or_bail(1, "CREATE TABLE public.ace_ctrl (id int PRIMARY KEY, v text)");

# Structure and data sync.  The sync worker on n2 reads exclude_from_dump
# from n2's own catalog: the built-ins and op_local, reserved on both nodes,
# are left out, while schemas reserved on n1 alone are copied like any
# other.  If node-local DDL had been queued, or the dump had not excluded
# pgedge_ace, this sync would recreate it on n2 or fail.
sub_create(2, 'sub_n2_n1', 1, repsets => ['default'], sync_structure => 1, sync_data => 1, timeout => 120);
is(scalar_query(2, "SELECT string_agg(nspname, ',' ORDER BY nspname) FROM pg_namespace " .
                   "WHERE nspname IN ('pgedge_ace', 'op_local', 'snowflake', 'lolor')"),
   '', 'schemas reserved on the subscriber did not reach it through the structure sync');
is(scalar_query(2, "SELECT string_agg(nspname, ',' ORDER BY nspname) FROM pg_namespace " .
                   "WHERE nspname IN ('ace', 'evict_ns', 'op_reserved')"),
   'ace,evict_ns,op_reserved', "schemas reserved on the provider alone are copied: the subscriber's catalog decides");
is(scalar_query(2, "SELECT to_regclass('public.ace_ctrl') IS NOT NULL AND to_regclass('public.guard_control') IS NOT NULL"),
   't', 'the ordinary public tables did');

psql_or_bail(1, "CREATE TABLE pgedge_ace.local_t (id int PRIMARY KEY)");
psql_or_bail(1, "INSERT INTO public.ace_ctrl VALUES (1, 'fence')");
ok(sync_nodes(1, 2), 'n2 caught up past the node-local DDL');
is(scalar_query(2, "SELECT v FROM public.ace_ctrl WHERE id = 1"), 'fence', 'the fence row arrived');
is(scalar_query(2, "SELECT count(*) FROM pg_namespace WHERE nspname = 'pgedge_ace'"), '0',
   'the node-local DDL issued after subscribing was not shipped either');
is(scalar_query(2, "SELECT status FROM spock.sub_show_status('sub_n2_n1')"), 'replicating',
   'the subscription is unaffected');

# ---------------------------------------------------------------------------
# Extension cleanup DDL and node-local extensions
# ---------------------------------------------------------------------------
# These sections need contrib extensions, so they skip where contrib is not
# installed.  The assertions are provider-side: this subscription follows
# only 'default', while AutoDDL queues into default_insert_only, so what
# must not happen is the statement being queued at all.
my $have_hstore = scalar_query(1, "SELECT count(*) FROM pg_available_extensions WHERE name = 'hstore'");
my $have_cube   = scalar_query(1, "SELECT count(*) FROM pg_available_extensions WHERE name IN ('cube', 'earthdistance')");
sub queued { return scalar_query(1, "SELECT count(*) FROM spock.queue") }
my $queued_text = "message #>> '{}'";

note("an extension's own cleanup DDL");
SKIP: {
    skip 'hstore not available (contrib not installed)', 4 unless $have_hstore eq '1';

    # An extension may run DDL of its own through a ddl_command_start
    # trigger while it is dropped, as lolor does.  A subscriber runs its own
    # copy when it applies the replicated DROP EXTENSION, so shipping the
    # cleanup too would run it twice there.  hstore and a trigger stand in
    # for an extension with such a path.
    psql_or_bail(1, "CREATE EXTENSION hstore");
    psql_or_bail(1, <<'SQL');
CREATE FUNCTION public.drop_ext_cleanup() RETURNS event_trigger AS $fn$
BEGIN
    EXECUTE 'CREATE TABLE IF NOT EXISTS public.cleanup_marker (id int primary key)';
END
$fn$ LANGUAGE plpgsql
SQL
    psql_or_bail(1, "CREATE EVENT TRIGGER drop_ext_cleanup ON ddl_command_start WHEN TAG IN ('DROP EXTENSION') " .
                    "EXECUTE FUNCTION public.drop_ext_cleanup()");
    my $q0 = queued();
    psql_or_bail(1, "SET spock.allow_ddl_from_functions = on; DROP EXTENSION hstore");
    is(scalar_query(1, "SELECT to_regclass('public.cleanup_marker') IS NOT NULL"), 't',
       "the trigger's DDL ran locally during the drop");
    is(queued() - $q0, 1, 'the drop queued exactly one statement');
    is(scalar_query(1, "SELECT count(*) FROM spock.tables WHERE relname = 'cleanup_marker' AND set_name IS NOT NULL"),
       '0', 'the node-local table was not placed in a replication set');
    is(scalar_query(1, "SELECT count(*) FROM spock.queue WHERE $queued_text ILIKE '%DROP EXTENSION%hstore%'"),
       '1', 'the one statement was the DROP EXTENSION itself');
    psql_or_bail(1, "DROP EVENT TRIGGER drop_ext_cleanup");
}

note('a node-local extension');
SKIP: {
    skip 'hstore not available (contrib not installed)', 14 unless $have_hstore eq '1';

    psql_or_bail(1, "SELECT spock.reserved_object_add('hstore', 'extension', p_replicate_ddl := false)");
    my $q0 = queued();
    my ($rc, $out, $err) = psql(1, "CREATE EXTENSION hstore");
    is($rc, 0, 'CREATE EXTENSION of a node-local extension succeeds');
    like($err, qr/DDL for extension "hstore" is not replicated/, 'and says it is not replicated');
    ($rc, $out, $err) = psql(1, "ALTER EXTENSION hstore UPDATE");
    is($rc, 0, 'ALTER EXTENSION of a node-local extension succeeds');
    ($rc, $out, $err) = psql(1, "COMMENT ON EXTENSION hstore IS 'node-local'");
    is($rc, 0, 'COMMENT ON EXTENSION of a node-local extension succeeds');
    like($err, qr/DDL for extension "hstore" is not replicated/, 'and is not replicated either');

    psql_fails(1, "SELECT spock.replicate_ddl('COMMENT ON EXTENSION hstore IS ''shipped''')",
               qr/spock\.replicate_ddl\(\) cannot replicate DDL for node-local extension "hstore"/,
               'replicate_ddl() of node-local extension DDL is refused');
    is(scalar_query(1, "SELECT obj_description(oid, 'pg_extension') FROM pg_extension WHERE extname = 'hstore'"),
       'node-local', 'the refused statement was rolled back');
    psql_fails(1, "DROP EXTENSION IF EXISTS hstore, spock_no_such_ext",
               qr/cannot drop node-local extension "hstore" together with extension "spock_no_such_ext"/,
               'a drop mixing node-local and replicated extensions is refused, naming both');
    is(scalar_query(1, "SELECT count(*) FROM pg_extension WHERE extname = 'hstore'"), '1', 'the refused drop was rolled back');
    ($rc, $out, $err) = psql(1, "DROP EXTENSION hstore");
    is($rc, 0, 'DROP EXTENSION of a node-local extension succeeds');
    is(scalar_query(1, "SELECT count(*) FROM pg_extension WHERE extname = 'hstore'"), '0', 'the extension was dropped locally');
    is(queued() - $q0, 0, 'none of the node-local extension DDL was queued');

    psql_or_bail(1, "SELECT spock.reserved_object_remove('hstore', 'extension')");
    $q0 = queued();
    psql_or_bail(1, "CREATE EXTENSION hstore");
    is(queued() - $q0, 1, 'without the reservation CREATE EXTENSION is queued as before');
    psql_or_bail(1, "DROP EXTENSION hstore");
    pass('and dropped again');
}

note('CREATE EXTENSION CASCADE into a node-local extension');
SKIP: {
    skip 'cube or earthdistance not available (contrib not installed)', 6 unless $have_cube eq '2';

    # earthdistance requires cube; shipped, its CASCADE would make a
    # subscriber create the node-local cube from the apply worker.
    psql_or_bail(1, "SELECT spock.reserved_object_add('cube', 'extension', p_replicate_ddl := false)");
    my $q0 = queued();
    psql_fails(1, "CREATE EXTENSION earthdistance CASCADE",
               qr/cannot create extension "earthdistance" with CASCADE.*\n.*node-local extension "cube"/s,
               'CASCADE into a node-local extension is refused, naming both');
    is(scalar_query(1, "SELECT count(*) FROM pg_extension WHERE extname IN ('cube', 'earthdistance')"), '0',
       'the refused CREATE was rolled back');
    psql_fails(1, "SELECT spock.replicate_ddl('CREATE EXTENSION earthdistance CASCADE')",
               qr/cannot create extension "earthdistance" with CASCADE/, 'replicate_ddl() of the same CASCADE is refused');
    is(scalar_query(1, "SELECT count(*) FROM pg_extension WHERE extname IN ('cube', 'earthdistance')"), '0',
       'and rolled back');
    is(queued() - $q0, 0, 'nothing was queued');
    psql_or_bail(1, "SELECT spock.reserved_object_remove('cube', 'extension')");
    pass('the reservation is removed again');
}

destroy_cluster('teardown');
done_testing();
