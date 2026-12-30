#!/usr/bin/env perl
#
# 050_ddl_replication.pl - DDL replication through replicate_ddl() and AutoDDL
#
# tier: pr
#
# DDL reaches a subscriber either explicitly, through
# spock.replicate_ddl(), which queues the statement into the ddl_sql set
# after running it locally, or automatically, through AutoDDL, which
# spock.enable_ddl_replication switches on: the utility hook queues every
# top-level DDL statement into default_insert_only and, with
# spock.include_ddl_repset, adds new tables to a replication set.
# spock.allow_ddl_from_functions extends AutoDDL to DDL run from
# functions, spock.deny_all_ddl refuses DDL on the node altogether, and
# spock.enable_quiet_mode turns AutoDDL's client messages into log lines.
#
# The test drives a two-node cluster with a subscription n2 <- n1 and
# asserts, in that order, the parameters' defaults, replicate_ddl() in its
# single, array and search_path forms, AutoDDL on and off, the table
# placement spock.include_ddl_repset controls, DDL from functions with
# spock.allow_ddl_from_functions on and off, the messages
# spock.enable_quiet_mode silences, and spock.deny_all_ddl both on the
# node issuing DDL and on a subscriber applying it.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(pg_major create_cluster destroy_cluster psql psql_or_bail psql_fails
                 scalar_query set_guc reset_guc sub_create sync_nodes
                 wait_for_sub_status wait_for_exception_log poll_query_until);

# The cluster is created with the three AutoDDL parameters on; the test
# turns them off per session where it needs to.
create_cluster(2, 'two-node cluster');
sub_create(2, 'sub_n2_n1', 1, sync_structure => 0, sync_data => 0);
# A replicated table for fence rows, placed in default by AutoDDL.
psql_or_bail(1, "CREATE TABLE public.fence (id serial PRIMARY KEY, v text)");

sub queued {
    return scalar_query(1, "SELECT count(*) FROM spock.queue");
}

sub table_on {
    my ($node, $table) = @_;
    return scalar_query($node, "SELECT count(*) FROM pg_tables WHERE schemaname || '.' || tablename = '$table'");
}

sub repsets_of {
    my ($node, $relname) = @_;
    return scalar_query($node, "SELECT coalesce(string_agg(set_name, ',' ORDER BY set_name), '') " .
                               "FROM spock.tables WHERE relname = '$relname' AND set_name IS NOT NULL");
}

note('parameters');
is(scalar_query(1, "SELECT string_agg(name || '=' || boot_val || '/' || context, ',' ORDER BY name) FROM pg_settings " .
                   "WHERE name IN ('spock.enable_ddl_replication', 'spock.include_ddl_repset', 'spock.allow_ddl_from_functions')"),
   'spock.allow_ddl_from_functions=off/user,spock.enable_ddl_replication=off/user,spock.include_ddl_repset=off/user',
   'the AutoDDL parameters are off by default and settable per session');
is(scalar_query(1, "SELECT string_agg(name || '=' || boot_val || '/' || context, ',' ORDER BY name) FROM pg_settings " .
                   "WHERE name IN ('spock.deny_all_ddl', 'spock.enable_quiet_mode')"),
   'spock.deny_all_ddl=off/superuser,spock.enable_quiet_mode=off/sighup',
   'deny_all_ddl is a superuser setting and enable_quiet_mode a reload setting, both off');
is(scalar_query(1, "SELECT current_setting('spock.enable_ddl_replication') || '/' || current_setting('spock.include_ddl_repset')"),
   'on/on', 'this cluster runs with AutoDDL and table placement on');

# ---------------------------------------------------------------------------
# replicate_ddl()
# ---------------------------------------------------------------------------
note('replicate_ddl()');
my $q0 = queued();
my ($rc, $out, $err) = psql(1, "SET spock.enable_ddl_replication = off;
    SELECT spock.replicate_ddl('CREATE TABLE public.explicit_t (id int PRIMARY KEY, v text)')");
is($out, 't', 'replicate_ddl() returns true') or diag($err);
is(queued() - $q0, 1, 'replicate_ddl() queued one statement');
is(scalar_query(1, "SELECT replication_sets FROM spock.queue ORDER BY queued_at DESC LIMIT 1"), '{ddl_sql}',
   'it was queued into ddl_sql');
is(table_on(1, 'public.explicit_t'), '1', 'the table was created on n1');
is(repsets_of(1, 'explicit_t'), '', 'replicate_ddl() does not add the table to a replication set');
ok(sync_nodes(1, 2), 'n2 caught up with the queued statement');
is(table_on(2, 'public.explicit_t'), '1', 'the table was created on n2');

# The array form's SQL body has a subquery without an alias, which
# PostgreSQL 15 rejects (#938); it is reported as TODO there.
TODO: {
    local $TODO = 'replicate_ddl(text[]) fails on PostgreSQL 15 (#938)' if pg_major() < 16;
    ($rc, $out, $err) = psql(1, "SET spock.enable_ddl_replication = off;
        SELECT string_agg(r::text, ',') FROM spock.replicate_ddl(ARRAY[
            'CREATE TABLE public.array_a (id int PRIMARY KEY)',
            'CREATE TABLE public.array_b (id int PRIMARY KEY)']) AS r");
    is($out, 'true,true', 'the array form runs every statement') or diag($err);
    ok(sync_nodes(1, 2), 'n2 caught up with the array statements');
    is(table_on(2, 'public.array_a') . table_on(2, 'public.array_b'), '11', 'both tables were created on n2');
}

psql_or_bail(1, "SET spock.enable_ddl_replication = off; CREATE SCHEMA app");
psql_or_bail(2, "SET spock.enable_ddl_replication = off; CREATE SCHEMA app");
($rc, $out, $err) = psql(1, "SET spock.enable_ddl_replication = off;
    SELECT spock.replicate_ddl('CREATE TABLE path_t (id int PRIMARY KEY)', '{ddl_sql}', 'app')");
is($out, 't', 'replicate_ddl() accepts a search_path') or diag($err);
ok(sync_nodes(1, 2), 'n2 caught up with the search_path statement');
is(table_on(1, 'app.path_t') . table_on(2, 'app.path_t'), '11',
   'an unqualified name resolves in the given search_path on both nodes');

psql_fails(1, "SET spock.enable_ddl_replication = off; SELECT spock.replicate_ddl('CREATE TABLE public.bad_t (id int PRIMARY KEY', '{no_such_set}')",
           qr/replication set no_such_set not found/, 'replicate_ddl() refuses an unknown replication set');
psql_fails(1, "SET spock.enable_ddl_replication = off; SELECT spock.replicate_ddl('CREATE TABLE public.bad_t (id int PRIMARY KEY')",
           qr/syntax error/, 'a statement that fails locally is reported');
is(table_on(1, 'public.bad_t'), '0', 'and leaves nothing behind');

# ---------------------------------------------------------------------------
# AutoDDL
# ---------------------------------------------------------------------------
note('AutoDDL on');
$q0 = queued();
($rc, $out, $err) = psql(1, "CREATE TABLE public.auto_t (id int PRIMARY KEY, v text)");
is($rc, 0, 'CREATE TABLE with AutoDDL on succeeds');
like($err, qr/DDL statement replicated\./, 'the client is told the statement was replicated');
is(queued() - $q0, 1, 'AutoDDL queued the statement');
is(scalar_query(1, "SELECT replication_sets FROM spock.queue ORDER BY queued_at DESC LIMIT 1"), '{default_insert_only}',
   'AutoDDL queues into default_insert_only');
is(repsets_of(1, 'auto_t'), 'default', 'include_ddl_repset placed the table with a primary key in default');
psql_or_bail(1, "INSERT INTO auto_t VALUES (1, 'auto')");
ok(sync_nodes(1, 2), 'n2 caught up with the AutoDDL statement and the row');
is(table_on(2, 'public.auto_t'), '1', 'the table arrived on n2');
is(repsets_of(2, 'auto_t'), 'default', 'the subscriber placed its copy in default as well');
is(scalar_query(2, "SELECT v FROM auto_t"), 'auto', 'and the row replicated through it');

psql_or_bail(1, "ALTER TABLE public.auto_t ADD COLUMN w int DEFAULT 7");
psql_or_bail(1, "INSERT INTO auto_t VALUES (2, 'two', 8)");
ok(sync_nodes(1, 2), 'n2 caught up with the ALTER TABLE');
is(scalar_query(2, "SELECT string_agg(id || ':' || coalesce(w::text, ''), ',' ORDER BY id) FROM auto_t"), '1:7,2:8',
   'the new column and its values arrived');

psql_or_bail(1, "DROP TABLE public.auto_t");
ok(sync_nodes(1, 2), 'n2 caught up with the DROP TABLE');
is(table_on(2, 'public.auto_t'), '0', 'the drop replicated');

note('AutoDDL off in the session');
$q0 = queued();
($rc, $out, $err) = psql(1, "SET spock.enable_ddl_replication = off; CREATE TABLE public.local_t (id int PRIMARY KEY)");
is($rc, 0, 'CREATE TABLE with AutoDDL off succeeds');
unlike($err, qr/replicated/, 'the client is not told anything about replication');
is(queued() - $q0, 0, 'nothing was queued');
is(repsets_of(1, 'local_t'), '', 'the table was not placed in a replication set');
psql_or_bail(1, "INSERT INTO fence (v) VALUES ('after local_t')");
ok(sync_nodes(1, 2), 'n2 caught up with a fence row');
is(table_on(2, 'public.local_t'), '0', 'the table stays on n1');

note('include_ddl_repset off');
$q0 = queued();
psql_or_bail(1, "SET spock.include_ddl_repset = off; CREATE TABLE public.unplaced_t (id int PRIMARY KEY)");
is(queued() - $q0, 1, 'the statement was still queued');
is(repsets_of(1, 'unplaced_t'), '', 'the table was not placed in a replication set');
ok(sync_nodes(1, 2), 'n2 caught up with the statement');
is(table_on(2, 'public.unplaced_t'), '1', 'the table arrived on n2 anyway');
psql_or_bail(1, "INSERT INTO unplaced_t VALUES (1)");
ok(sync_nodes(1, 2), 'n2 caught up with the row');
is(scalar_query(2, "SELECT count(*) FROM unplaced_t"), '0', 'its rows do not replicate, since it is in no set');

note('DDL from functions');
$q0 = queued();
psql_or_bail(1, q{DO $$ BEGIN EXECUTE 'CREATE TABLE public.from_fn_on (id int PRIMARY KEY)'; END $$});
is(queued() - $q0, 1, 'DDL from a DO block is queued with allow_ddl_from_functions on');
is(repsets_of(1, 'from_fn_on'), 'default', 'and the table is placed in default');
ok(sync_nodes(1, 2), 'n2 caught up with the statement from the function');
is(table_on(2, 'public.from_fn_on'), '1', 'the table arrived on n2');

$q0 = queued();
psql_or_bail(1, q{SET spock.allow_ddl_from_functions = off;
    DO $$ BEGIN EXECUTE 'CREATE TABLE public.from_fn_off (id int PRIMARY KEY)'; END $$});
is(queued() - $q0, 0, 'DDL from a DO block is not queued with allow_ddl_from_functions off');
is(repsets_of(1, 'from_fn_off'), '', 'and the table is not placed in a replication set');
psql_or_bail(1, "INSERT INTO fence (v) VALUES ('after from_fn_off')");
ok(sync_nodes(1, 2), 'n2 caught up with a fence row');
is(table_on(2, 'public.from_fn_off'), '0', 'the table stays on n1');

$q0 = queued();
psql_or_bail(1, q{DO $$ BEGIN EXECUTE 'CREATE SCHEMA fn_schema'; END $$});
is(queued() - $q0, 0, 'CREATE SCHEMA from a function is never queued');

# ---------------------------------------------------------------------------
# enable_quiet_mode
# ---------------------------------------------------------------------------
note('enable_quiet_mode');
psql_or_bail(1, "CREATE TABLE public.loud_t (id int PRIMARY KEY); CREATE VIEW public.loud_v AS SELECT * FROM public.loud_t");
($rc, $out, $err) = psql(1, "DROP TABLE public.loud_t CASCADE");
like($err, qr/drop cascades to table loud_t membership in replication set default/,
     'without quiet mode the replication set membership dropped with the table is reported');
like($err, qr/INFO:  DDL statement replicated\./, 'and the replication notice is shown');

set_guc(1, 'spock.enable_quiet_mode', 'on');
ok(poll_query_until(1, "SHOW spock.enable_quiet_mode", 'on'), 'quiet mode is on');
psql_or_bail(1, "CREATE TABLE public.quiet_t (id int PRIMARY KEY); CREATE VIEW public.quiet_v AS SELECT * FROM public.quiet_t");
$q0 = queued();
($rc, $out, $err) = psql(1, "DROP TABLE public.quiet_t CASCADE");
is($rc, 0, 'DROP TABLE CASCADE succeeds in quiet mode');
unlike($err, qr/membership in replication set/, 'the membership drop is not reported to the client');
unlike($err, qr/DDL statement replicated/, 'the replication notice is not shown to the client');
like($err, qr/drop cascades to view quiet_v/, "PostgreSQL's own cascade notice is still shown");
is(queued() - $q0, 1, 'the statement is still queued');
ok(sync_nodes(1, 2), 'n2 caught up with the quiet drop');
is(scalar_query(2, "SELECT count(*) FROM pg_views WHERE viewname = 'quiet_v'"), '0', 'the drop and its cascade replicated');
reset_guc(1, 'spock.enable_quiet_mode');

# ---------------------------------------------------------------------------
# deny_all_ddl
# ---------------------------------------------------------------------------
note('deny_all_ddl on the node issuing DDL');
set_guc(1, 'spock.deny_all_ddl', 'on');
ok(poll_query_until(1, "SHOW spock.deny_all_ddl", 'on'), 'deny_all_ddl is on');
psql_fails(1, "CREATE TABLE public.denied_t (id int PRIMARY KEY)",
           qr/cannot execute CREATE TABLE within spock cluster/, 'CREATE TABLE is refused');
psql_fails(1, "ALTER TABLE public.explicit_t ADD COLUMN w int",
           qr/cannot execute ALTER TABLE within spock cluster/, 'ALTER TABLE is refused');
psql_fails(1, "SELECT spock.replicate_ddl('CREATE TABLE public.denied_t (id int PRIMARY KEY)')",
           qr/cannot execute CREATE TABLE within spock cluster/, 'replicate_ddl() is refused too');
is(table_on(1, 'public.denied_t'), '0', 'nothing was created');
psql_or_bail(1, "INSERT INTO fence (v) VALUES ('dml under deny_all_ddl')");
ok(sync_nodes(1, 2), 'DML still replicates');
is(scalar_query(2, "SELECT v FROM fence ORDER BY id DESC LIMIT 1"), 'dmlunderdeny_all_ddl', 'the row arrived');
# ALTER SYSTEM counts as DDL, so the parameter cannot be reset the way it
# was set; a session has to switch it off first.
psql_fails(1, "ALTER SYSTEM RESET spock.deny_all_ddl",
           qr/cannot execute ALTER SYSTEM within spock cluster/, 'ALTER SYSTEM is refused as well');
psql_or_bail(1, "SET spock.deny_all_ddl = off; ALTER SYSTEM RESET spock.deny_all_ddl; SELECT pg_reload_conf()");
ok(poll_query_until(1, "SHOW spock.deny_all_ddl", 'off'), 'deny_all_ddl is off again once a session switched it off and reset it');
psql_or_bail(1, "CREATE TABLE public.allowed_t (id int PRIMARY KEY)");
is(table_on(1, 'public.allowed_t'), '1', 'DDL works again');

note('deny_all_ddl on a subscriber applying DDL');
set_guc(2, 'spock.deny_all_ddl', 'on');
ok(poll_query_until(2, "SHOW spock.deny_all_ddl", 'on'), 'deny_all_ddl is on on n2');
psql_or_bail(1, "CREATE TABLE public.denied_on_n2 (id int PRIMARY KEY)");
# The apply worker runs the queued statement through the same utility hook
# and is refused; with spock.exception_behaviour = sub_disable that
# disables the subscription and logs the failure.
ok(wait_for_sub_status(2, 'sub_n2_n1', 'disabled', 60), 'the subscription is disabled after the refused DDL');
ok(wait_for_exception_log(2, "error_message LIKE '%cannot execute CREATE TABLE within spock cluster%'"),
   'the refusal is in the exception log');
is(table_on(2, 'public.denied_on_n2'), '0', 'the table was not created on n2');
psql_or_bail(2, "SET spock.deny_all_ddl = off; ALTER SYSTEM RESET spock.deny_all_ddl; SELECT pg_reload_conf()");
ok(poll_query_until(2, "SHOW spock.deny_all_ddl", 'off'), 'deny_all_ddl is off again on n2');
psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1')");
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 60), 'the subscription replicates again');
ok(sync_nodes(1, 2), 'n2 caught up with n1');
is(table_on(2, 'public.denied_on_n2'), '1', 'the DDL is applied once the node allows it');

destroy_cluster('teardown');
done_testing();
