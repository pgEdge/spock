#!/usr/bin/env perl
#
# 008_core_guc_readonly.pl - the spock.readonly parameter and
#                            spock.terminate_active_transactions()
#
# tier: pr
#
# spock.readonly puts a node into read-only mode without touching
# PostgreSQL's own settings.  'local' refuses writes from non-superuser
# sessions while replicated changes keep being applied; 'all' also holds
# the apply workers, which wait between transactions until the node is
# writable again; 'user' is the old spelling of 'local'.  Superusers are
# exempt in every mode.  spock.terminate_active_transactions() is the
# companion for switching a busy node: it cancels every transaction in
# progress.
#
# The test drives a two-node cluster with a subscription n2 <- n1 and a
# plain application role on n2.  It asserts the parameter's default and
# metadata, that 'local' refuses the role's INSERT, UPDATE, DELETE,
# TRUNCATE and DDL while SELECT and superuser writes still work, that rows
# from n1 keep arriving in 'local' mode, that 'all' holds apply without
# restarting the worker and lets it resume once reset, and that
# terminate_active_transactions() cancels an open transaction.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster psql psql_or_bail psql_ok
                 psql_fails scalar_query set_guc reset_guc sub_create
                 sync_nodes poll_query_until apply_worker_pid
                 psql_background psql_background_wait);

create_cluster(2, 'two-node cluster');

my $guc = 'spock.readonly';

note('default and metadata');
is(scalar_query(2, "SHOW $guc"), 'off', "$guc defaults to off");
is(scalar_query(2, "SELECT context FROM pg_settings WHERE name = '$guc'"), 'superuser',
   "$guc can only be set by a superuser");
is(scalar_query(2, "SELECT array_to_string(enumvals, ',') FROM pg_settings WHERE name = '$guc'"),
   'off,local,all', "$guc accepts off, local and all ('user' is a hidden alias of local)");
is(scalar_query(2, "SELECT readonly_mode FROM spock.node_status"), 'off',
   'node_status shows the read-only mode');

note('an application role on the subscriber');
my $ddl = "CREATE TABLE public.ro_rows (id int PRIMARY KEY, v text)";
psql_or_bail(1, $ddl);
psql_or_bail(2, $ddl);
psql_or_bail(2, "CREATE ROLE app LOGIN; GRANT ALL ON public.ro_rows TO app; GRANT CREATE ON SCHEMA public TO app");
my %app = (user => 'app');
psql_ok(2, "INSERT INTO ro_rows VALUES (1, 'written while off')", 'the role can write while readonly is off');

sub_create(2, 'sub_n2_n1', 1, repsets => ['default'], sync_structure => 0, sync_data => 0);

note("readonly = 'local' refuses writes from the role");
set_guc(2, $guc, 'local');
ok(poll_query_until(2, "SHOW $guc", 'local'), "$guc reads local in a new session");
is(scalar_query(2, "SELECT readonly_mode FROM spock.node_status"), 'local', 'node_status reflects the change');

my $refused = qr/cannot execute \w+(?: \w+)? in a read-only transaction/;
for my $stmt (['INSERT', "INSERT INTO ro_rows VALUES (2, 'refused')"],
              ['UPDATE', "UPDATE ro_rows SET v = 'refused' WHERE id = 1"],
              ['DELETE', "DELETE FROM ro_rows WHERE id = 1"],
              ['TRUNCATE', "TRUNCATE ro_rows"],
              ['CREATE TABLE', "CREATE TABLE public.ro_ddl (id int)"]) {
    my ($what, $sql) = @$stmt;
    my ($rc, $out, $err) = psql(2, $sql, %app);
    ok($rc != 0 && $err =~ $refused, "$what from the role is refused in local mode") or diag($err);
}
is(scalar_query(2, "SELECT count(*) FROM ro_rows"), '1', 'the refused statements changed nothing');
my ($rc, $out, $err) = psql(2, "SELECT v FROM ro_rows WHERE id = 1", %app);
is($out, 'written while off', 'the role can still read');
psql_ok(2, "INSERT INTO ro_rows VALUES (2, 'superuser in local')", 'a superuser still writes in local mode');

note("readonly = 'local' keeps applying replicated changes");
psql_or_bail(1, "INSERT INTO ro_rows VALUES (3, 'from_n1_in_local')");
ok(sync_nodes(1, 2), 'the apply worker is not held in local mode');
is(scalar_query(2, "SELECT v FROM ro_rows WHERE id = 3"), 'from_n1_in_local',
   'the row from n1 arrived while the node was read-only for the role');

note("readonly = 'user' is the old spelling of 'local'");
set_guc(2, $guc, 'user');
ok(poll_query_until(2, "SHOW $guc", 'local'), "'user' is shown as local");
($rc, $out, $err) = psql(2, "INSERT INTO ro_rows VALUES (4, 'refused')", %app);
ok($rc != 0 && $err =~ $refused, 'the role is refused under the old spelling') or diag($err);

note("readonly = 'all' holds the apply worker");
my $worker_before = apply_worker_pid(2, 'sub_n2_n1');
like($worker_before, qr/^\d+$/, 'the apply worker is running before the switch');
set_guc(2, $guc, 'all');
ok(poll_query_until(2, "SHOW $guc", 'all'), "$guc reads all");
psql_or_bail(1, "INSERT INTO ro_rows VALUES (5, 'from_n1_in_all')");
ok(!sync_nodes(1, 2, undef, 5), 'n2 does not catch up with n1 within 5 seconds');
is(scalar_query(2, "SELECT count(*) FROM ro_rows WHERE id = 5"), '0', 'the row from n1 is held back');
is(apply_worker_pid(2, 'sub_n2_n1'), $worker_before, 'the apply worker waits rather than exiting');
is(scalar_query(2, "SELECT sub_enabled FROM spock.subscription WHERE sub_name = 'sub_n2_n1'"), 't',
   'the subscription stays enabled');
psql_ok(2, "INSERT INTO ro_rows VALUES (6, 'superuser in all')", 'a superuser still writes in all mode');

note('apply resumes when readonly is reset');
reset_guc(2, $guc);
ok(poll_query_until(2, "SHOW $guc", 'off'), "$guc is off again");
ok(sync_nodes(1, 2), 'n2 catches up with n1 once writable');
is(scalar_query(2, "SELECT v FROM ro_rows WHERE id = 5"), 'from_n1_in_all', 'the held row is applied');
is(apply_worker_pid(2, 'sub_n2_n1'), $worker_before, 'the same apply worker carried on');
($rc, $out, $err) = psql(2, "INSERT INTO ro_rows VALUES (7, 'role after reset')", %app);
is($rc, 0, 'the role can write again after the reset') or diag($err);

note('terminate_active_transactions()');
my $session = psql_background(2, "BEGIN; SELECT pg_sleep(60); COMMIT", %app);
ok(poll_query_until(2, "SELECT count(*) = 1 FROM pg_stat_activity WHERE usename = 'app' " .
                       "AND state = 'active' AND query LIKE '%pg_sleep(60)%'"),
   'a transaction of the role is in progress');
is(scalar_query(2, "SELECT spock.terminate_active_transactions()"), 't',
   'terminate_active_transactions() returns true');
my ($bg_rc, $bg_out, $bg_err) = psql_background_wait($session);
isnt($bg_rc, 0, 'the open transaction was cancelled');
like($bg_err, qr/canceling statement due to conflict with recovery|terminating connection/,
     'the session was told why');

destroy_cluster('teardown');
done_testing();
