#!/usr/bin/env perl
#
# 110_sub_create.pl - spock.sub_create() and its options
#
# tier: pr
#
# sub_create() registers a subscription to a provider, copies structure and
# data when asked, creates the replication slot on the provider and the
# replication origin locally, and starts the apply worker.  On a two-node
# cluster the test creates a subscription with structure and data sync and
# asserts everything it leaves behind (catalog row, sub_show_status, slot,
# origin, the synced table and rows, later rows replicating); then the
# refusals and warnings (duplicate name, bad name, unreachable provider, a
# second dsn for a known node, sync on a disabled subscription, overlapping
# replication sets); then a subscription with skip_schema, apply_delay and
# force_text_transfer, asserting that the skipped schema is not synced, that
# rows arrive no earlier than the delay and that the provider streams text.

use strict;
use warnings;
use lib 't';
use Test::More;
use Time::HiRes qw(time);
use SpockTest qw(create_cluster destroy_cluster node_conninfo node_port
                 psql psql_or_bail psql_fails scalar_query sub_drop
                 wait_for_sub_status wait_for_row poll_query_until);

create_cluster(2, 'two-node cluster');

# Without a password: the server masks a dsn from the word "password" on
# in its messages, which would hide the text some checks below look for.
(my $dsn1 = node_conninfo(1)) =~ s/\s*password=\S+//;
my $sub  = 'test_subscription';

note('sub_create with structure and data sync');

psql_or_bail(1, "SELECT spock.repset_create('test_repset'); " .
                "CREATE TABLE public.subscription_data (id serial PRIMARY KEY, name text, value int); " .
                "SELECT spock.repset_add_table('test_repset', 'public.subscription_data'); " .
                "INSERT INTO public.subscription_data (name, value) VALUES ('one', 100), ('two', 200)");

my $sub_id = scalar_query(2,
    "SELECT spock.sub_create('$sub', '$dsn1', ARRAY['test_repset'], true, true)");
like($sub_id, qr/^\d+$/, 'sub_create returns the subscription id');
psql_or_bail(2, "SELECT spock.sub_wait_for_sync('$sub')");
pass('sub_wait_for_sync returns once the initial sync is done');

is(scalar_query(2, "SELECT count(*) FROM public.subscription_data"), '2',
   'structure and data were synced to the subscriber');
ok(wait_for_sub_status(2, $sub, 'replicating'), 'the subscription is replicating');

my $slot = scalar_query(2,
    "SELECT spock.spock_gen_slot_name(current_database(), 'n1', '$sub')");
is(scalar_query(2, "SELECT format('%s|%s|%s|%s|%s', status, provider_node, slot_name, " .
                   "replication_sets, coalesce(array_length(forward_origins, 1), 0)) " .
                   "FROM spock.sub_show_status('$sub')"),
   "replicating|n1|$slot|{test_repset}|0",
   'sub_show_status reports status, provider, slot, replication sets and no forward origins');
is(scalar_query(2, "SELECT format('%s|%s|%s|%s|%s', sub_enabled, sub_apply_delay, " .
                   "sub_force_text_transfer, sub_skip_lsn = '0/0'::pg_lsn, sub_created_at IS NOT NULL) " .
                   "FROM spock.subscription WHERE sub_id = $sub_id"),
   't|00:00:00|f|t|t', 'spock.subscription holds the defaults for the unset options');
is(scalar_query(1, "SELECT format('%s|%s|%s', plugin, database, active) FROM pg_replication_slots " .
                   "WHERE slot_name = '$slot'"),
   'spock_output|regression|t', 'the provider has an active spock_output slot for the subscription');
is(scalar_query(2, "SELECT count(*) FROM pg_replication_origin WHERE roname = '$slot'"), '1',
   'the subscriber has a replication origin named after the slot');
is(scalar_query(2, "SELECT status FROM spock.sub_show_table('$sub', 'public.subscription_data')"),
   'replicating', 'sub_show_table reports the synced table as replicating');

psql_or_bail(1, "INSERT INTO public.subscription_data (name, value) VALUES ('three', 300)");
ok(wait_for_row(2, 'public.subscription_data', "name = 'three'"),
   'a row inserted after the sync replicates');

note('refused and warned sub_create calls');

psql_fails(2, "SELECT spock.sub_create('$sub', '$dsn1', ARRAY['test_repset'])",
           qr/subscription $sub already exists/, 'a duplicate subscription name is refused');
psql_fails(2, "SELECT spock.sub_create('', '$dsn1', ARRAY['test_repset'])",
           qr/too short/, 'an empty subscription name is refused');
psql_fails(2, "SELECT spock.sub_create('bad name', '$dsn1', ARRAY['test_repset'])",
           qr/invalid character/, 'a subscription name with a space is refused');
my $dead = "host=127.0.0.1 port=" . (node_port(2) + 10) . " dbname=regression user=regression";
psql_fails(2, "SELECT spock.sub_create('sub_dead', '$dead', ARRAY['test_repset'])",
           qr/could not connect/i, 'an unreachable provider is refused at create time');
psql_fails(2, "SELECT spock.sub_create('sub_other_dsn', '$dsn1 connect_timeout=10', " .
              "ARRAY['default'], false, false)",
           qr/points to existing node "n1" with different dsn/,
           'a second dsn for a node already known is refused');
psql_fails(2, "SELECT spock.sub_create('sub_disabled_sync', '$dsn1', ARRAY['default'], " .
              "true, false, enabled := false)",
           qr/in disabled state is not allowed to synchronize/,
           'a disabled subscription may not sync structure or data');
is(scalar_query(2, "SELECT count(*) FROM spock.subscription"), '1',
   'none of the refused calls left a subscription behind');

my ($rc, $out, $err) = psql(2,
    "SELECT spock.sub_create('sub_overlap', '$dsn1', ARRAY['test_repset'], false, false, " .
    "enabled := false)");
is($rc, 0, 'a second subscription to the same provider and set is allowed');
like($err, qr/existing subscription "$sub" to node "n1" already subscribes to replication set "test_repset"/,
     'but it warns about the overlapping replication set');
sub_drop(2, 'sub_overlap');

note('skip_schema, apply_delay and force_text_transfer');

# Structure sync restores the whole provider schema with pg_restore, which
# fails on the tables the first subscription already copied; so the table is
# created by hand here and the data copy alone is left to the subscription.
# skipme.opt_skipped does not exist on the subscriber, so the copy only
# succeeds if skip_schema keeps it out of the data sync.
psql_or_bail(2, "CREATE TABLE public.opt_tbl (id int PRIMARY KEY, v text)");
psql_or_bail(1, "SELECT spock.repset_create('opt_repset'); " .
                "CREATE SCHEMA skipme; " .
                "CREATE TABLE public.opt_tbl (id int PRIMARY KEY, v text); " .
                "CREATE TABLE skipme.opt_skipped (id int PRIMARY KEY); " .
                "SELECT spock.repset_add_table('opt_repset', 'public.opt_tbl'); " .
                "SELECT spock.repset_add_table('opt_repset', 'skipme.opt_skipped'); " .
                "INSERT INTO public.opt_tbl VALUES (1, 'synced'); " .
                "INSERT INTO skipme.opt_skipped VALUES (1)");
psql_or_bail(2,
    "SELECT spock.sub_create(subscription_name := 'sub_opts', provider_dsn := '$dsn1', " .
    "replication_sets := ARRAY['opt_repset'], synchronize_structure := false, " .
    "synchronize_data := true, apply_delay := '2 seconds', force_text_transfer := true, " .
    "skip_schema := ARRAY['skipme'])");
psql_or_bail(2, "SELECT spock.sub_wait_for_sync('sub_opts')");
ok(wait_for_sub_status(2, 'sub_opts', 'replicating'), 'the subscription with options is replicating');

is(scalar_query(2, "SELECT format('%s|%s|%s', sub_apply_delay, sub_force_text_transfer, " .
                   "sub_skip_schema) FROM spock.subscription WHERE sub_name = 'sub_opts'"),
   '00:00:02|t|{skipme}', 'spock.subscription holds apply_delay, force_text_transfer and skip_schema');
is(scalar_query(2, "SELECT count(*) FROM public.opt_tbl"), '1', 'the table outside skip_schema had its data copied');
is(scalar_query(2, "SELECT count(*) FROM pg_namespace WHERE nspname = 'skipme'"), '0',
   'the skipped schema was left out of the data copy');

my $opt_slot = scalar_query(2, "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_opts'");
ok(poll_query_until(1, "SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'walsender' " .
                       "AND query LIKE '%$opt_slot%' AND query LIKE '%\"binary.want_binary_basetypes\" ''0''%'", '1'),
   'force_text_transfer makes the walsender stream text instead of binary');

my $t0 = time();
psql_or_bail(1, "INSERT INTO public.opt_tbl VALUES (2, 'delayed')");
ok(wait_for_row(2, 'public.opt_tbl', "id = 2", 30), 'the delayed row arrives');
my $elapsed = time() - $t0;
cmp_ok($elapsed, '>=', 1.8, sprintf('it arrived no earlier than apply_delay (%.1fs)', $elapsed));

sub_drop(2, 'sub_opts');
destroy_cluster('teardown');
done_testing();
