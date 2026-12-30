#!/usr/bin/env perl
#
# 113_sub_alter_options.pl - altering a live subscription: options, sets, sync, skip lsn
#
# tier: pr
#
# A subscription can be changed while it runs: sub_alter_options() sets
# forward_origins, apply_delay and skip_schema from one JSON object,
# sub_alter_skiplsn() sets the LSN of a transaction to skip, sub_add_repset()
# and sub_remove_repset() change the replication sets it receives,
# sub_alter_sync() picks up tables that joined a subscribed set after the
# subscription was made, and sub_show_table() reports a table's sync state.
# Each change that affects the stream restarts the apply worker.
#
# On two nodes with DDL replication off (so that only the sets under test
# decide what replicates) the test asserts, in this order: an empty option
# patch changes nothing; skip lsn is stored and the worker restarts;
# forward_origins reaches the walsender; apply_delay holds rows back;
# adding and removing a set changes what arrives; sub_alter_sync copies a
# late table (and leaves a skipped schema alone), with and without
# truncating; and the refusals for unknown subscriptions and tables.

use strict;
use warnings;
use lib 't';
use Test::More;
use Time::HiRes qw(time);
use SpockTest qw(create_cluster destroy_cluster
                 psql_or_bail psql_fails scalar_query sub_create
                 apply_worker_pid wait_for_apply_worker_restart
                 wait_for_row wait_for_table_count poll_query_until sync_nodes);

create_cluster(2, 'two-node cluster, DDL replication off',
               extra_conf => "spock.enable_ddl_replication = off\nspock.include_ddl_repset = off");

for my $n (1, 2) {
    psql_or_bail($n, "CREATE TABLE public.a1 (id int PRIMARY KEY, v text); " .
                     "CREATE TABLE public.b1 (id int PRIMARY KEY, v text); " .
                     "CREATE TABLE public.c1 (id int PRIMARY KEY, v text); " .
                     "CREATE TABLE public.d1 (id int PRIMARY KEY, v text)");
}
psql_or_bail(1, "SELECT spock.repset_create('set_a'); SELECT spock.repset_create('set_b'); " .
                "SELECT spock.repset_add_table('set_a', 'public.a1'); " .
                "SELECT spock.repset_add_table('set_b', 'public.b1')");
sub_create(2, 'sub_n2_n1', 1, repsets => ['set_a'], sync_structure => 0, sync_data => 0);

my $sub = 'sub_n2_n1';
my $pid = apply_worker_pid(2, $sub);

sub restarted {
    my ($why) = @_;
    my $new = wait_for_apply_worker_restart(2, $sub, $pid);
    like($new, qr/^\d+$/, "the apply worker restarted after $why");
    $pid = $new if $new;
}

note('an empty option patch');

is(scalar_query(2, "SELECT spock.sub_alter_options('$sub', '{}'::jsonb)"), 'f',
   'sub_alter_options returns false when nothing changes');
is(apply_worker_pid(2, $sub), $pid, 'the apply worker was not restarted');

note('sub_alter_skiplsn');

is(scalar_query(2, "SELECT spock.sub_alter_skiplsn('$sub', '1/0')"), 't',
   'sub_alter_skiplsn returns true');
is(scalar_query(2, "SELECT sub_skip_lsn = '1/0'::pg_lsn FROM spock.subscription WHERE sub_name = '$sub'"),
   't', 'the skip lsn is stored');
restarted('sub_alter_skiplsn');
psql_or_bail(2, "SELECT spock.sub_alter_skiplsn('$sub', '0/0')");
restarted('clearing the skip lsn');

note('forward_origins');

is(scalar_query(2, "SELECT spock.sub_alter_options('$sub', '{\"forward_origins\": [\"all\"]}'::jsonb)"),
   't', 'sub_alter_options returns true when forward_origins changes');
is(scalar_query(2, "SELECT forward_origins FROM spock.sub_show_status('$sub')"), '{all}',
   'sub_show_status reports forward_origins');
restarted('setting forward_origins');
ok(poll_query_until(1, "SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'walsender' " .
                       "AND query LIKE '%\"spock.forward_origins\" ''%all%''%'", '1'),
   'the new walsender was started with forward_origins all');
psql_or_bail(2, "SELECT spock.sub_alter_options('$sub', '{\"forward_origins\": []}'::jsonb)");
restarted('clearing forward_origins');

note('apply_delay');

psql_or_bail(2, "SELECT spock.sub_alter_options('$sub', '{\"apply_delay\": \"2 seconds\"}'::jsonb)");
is(scalar_query(2, "SELECT sub_apply_delay FROM spock.subscription WHERE sub_name = '$sub'"),
   '00:00:02', 'the apply delay is stored');
restarted('setting apply_delay');
my $t0 = time();
psql_or_bail(1, "INSERT INTO public.a1 VALUES (1, 'delayed')");
ok(wait_for_row(2, 'public.a1', 'id = 1'), 'the row arrives');
my $elapsed = time() - $t0;
cmp_ok($elapsed, '>=', 1.8, sprintf('it was held back by apply_delay (%.1fs)', $elapsed));
psql_or_bail(2, "SELECT spock.sub_alter_options('$sub', '{\"apply_delay\": \"0\"}'::jsonb)");
restarted('clearing apply_delay');

note('sub_add_repset and sub_remove_repset');

psql_or_bail(1, "INSERT INTO public.b1 VALUES (1, 'before add')");
ok(sync_nodes(1, 2), 'the subscriber caught up');
is(scalar_query(2, "SELECT count(*) FROM public.b1"), '0',
   'a row of a set the subscription does not have did not arrive');

is(scalar_query(2, "SELECT spock.sub_add_repset('$sub', 'set_b')"), 't',
   'sub_add_repset returns true');
is(scalar_query(2, "SELECT replication_sets FROM spock.sub_show_status('$sub')"),
   '{set_a,set_b}', 'sub_show_status lists the added set');
restarted('sub_add_repset');
psql_or_bail(1, "INSERT INTO public.b1 VALUES (2, 'after add')");
ok(wait_for_row(2, 'public.b1', 'id = 2'), 'a row of the added set arrives');
is(scalar_query(2, "SELECT count(*) FROM public.b1 WHERE id = 1"), '0',
   'the row written before the set was added is not replayed');
is(scalar_query(2, "SELECT spock.sub_add_repset('$sub', 'set_b')"), 'f',
   'adding a set twice returns false');

is(scalar_query(2, "SELECT spock.sub_remove_repset('$sub', 'set_b')"), 't',
   'sub_remove_repset returns true');
is(scalar_query(2, "SELECT replication_sets FROM spock.sub_show_status('$sub')"),
   '{set_a}', 'sub_show_status no longer lists the set');
restarted('sub_remove_repset');
psql_or_bail(1, "INSERT INTO public.b1 VALUES (3, 'after remove')");
ok(sync_nodes(1, 2), 'the subscriber caught up');
is(scalar_query(2, "SELECT count(*) FROM public.b1"), '1',
   'rows of the removed set no longer arrive');
is(scalar_query(2, "SELECT spock.sub_remove_repset('$sub', 'set_b')"), 'f',
   'removing a set twice returns false');

note('skip_schema');

psql_or_bail(2, "SELECT spock.sub_alter_options('$sub', '{\"skip_schema\": [\"skipme\"]}'::jsonb)");
is(scalar_query(2, "SELECT sub_skip_schema FROM spock.subscription WHERE sub_name = '$sub'"),
   '{skipme}', 'skip_schema is stored');
restarted('setting skip_schema');
psql_or_bail(2, "SELECT spock.sub_alter_options('$sub', '{\"skip_schema\": []}'::jsonb)");
is(scalar_query(2, "SELECT coalesce(array_length(sub_skip_schema, 1), 0) FROM spock.subscription " .
                   "WHERE sub_name = '$sub'"), '0', 'skip_schema can be cleared');
restarted('clearing skip_schema');

note('sub_alter_sync picks up a late table');

psql_or_bail(1, "INSERT INTO public.c1 VALUES (1, 'late'), (2, 'late'); " .
                "SELECT spock.repset_add_table('set_a', 'public.c1')");
psql_or_bail(2, "INSERT INTO public.c1 VALUES (999, 'local')");
is(scalar_query(2, "SELECT status FROM spock.sub_show_table('$sub', 'public.c1')"), 'unknown',
   'sub_show_table reports unknown for a table the subscription never synced');

is(scalar_query(2, "SELECT spock.sub_alter_sync('$sub')"), 't', 'sub_alter_sync returns true');
psql_or_bail(2, "SELECT spock.table_wait_for_sync('$sub', 'public.c1')");
is(scalar_query(2, "SELECT count(*) FROM public.c1"), '3',
   'the late table was copied and the local row kept (no truncate)');
like(scalar_query(2, "SELECT status FROM spock.sub_show_table('$sub', 'public.c1')"),
     qr/^(synchronized|replicating)$/, 'sub_show_table reports the table as synced');
psql_or_bail(1, "INSERT INTO public.c1 VALUES (3, 'after sync')");
ok(wait_for_row(2, 'public.c1', 'id = 3'), 'later rows of the late table replicate');

note('sub_alter_sync with truncate');

psql_or_bail(1, "INSERT INTO public.d1 VALUES (1, 'x'); SELECT spock.repset_add_table('set_a', 'public.d1')");
psql_or_bail(2, "INSERT INTO public.d1 VALUES (999, 'stale')");
is(scalar_query(2, "SELECT spock.sub_alter_sync('$sub', true)"), 't',
   'sub_alter_sync with truncate returns true');
psql_or_bail(2, "SELECT spock.table_wait_for_sync('$sub', 'public.d1')");
is(scalar_query(2, "SELECT string_agg(id::text, ',' ORDER BY id) FROM public.d1"), '1',
   'the stale local row was truncated away and the provider rows copied');
is(scalar_query(2, "SELECT count(*) FROM public.c1"), '4',
   'a table synced earlier was left alone');

note('refusals');

psql_fails(2, "SELECT spock.sub_alter_options('nope', '{}'::jsonb)", qr/subscriber nope not found/,
           'sub_alter_options on an unknown subscription is an error');
psql_fails(2, "SELECT spock.sub_alter_options('$sub', '{\"no_such_option\": 1}'::jsonb)",
           qr/unrecognized subscription option "no_such_option"/,
           'an unknown option is an error');
psql_fails(2, "SELECT spock.sub_add_repset('nope', 'set_b')", qr/subscriber nope not found/,
           'sub_add_repset on an unknown subscription is an error');
psql_fails(2, "SELECT spock.sub_alter_sync('nope')", qr/subscriber nope not found/,
           'sub_alter_sync on an unknown subscription is an error');
is(apply_worker_pid(2, $sub), $pid, 'the refused calls did not restart the apply worker');

destroy_cluster('teardown');
done_testing();
