#!/usr/bin/env perl
#
# 124_repset_output_plugin_filters.pl - the output plugin's replication_set_names and replicate_only_table
#
# tier: pr
#
# A subscriber tells the spock_output plugin which replication sets it wants
# with the START_REPLICATION option spock.replication_set_names; the sync
# worker, copying one table, narrows the stream to that table with
# spock.replicate_only_table.  The test decodes a slot through
# pg_logical_slot_peek_changes() with the JSON protocol and those options
# and asserts which changes come out: by set, by several sets, by the set's
# operation flags, by one table regardless of sets, and the error for an
# unknown set.  It then checks that a real
# subscription's walsender was started with the sets it subscribes to.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster
                 psql psql_or_bail psql_fails scalar_query sub_create
                 apply_worker_pid wait_for_apply_worker_restart poll_query_until);

create_cluster(2, 'two-node cluster, DDL replication off',
               extra_conf => "spock.enable_ddl_replication = off\nspock.include_ddl_repset = off");

psql_or_bail(1, "CREATE TABLE public.t_a (id int PRIMARY KEY, v text); " .
                "CREATE TABLE public.t_b (id int PRIMARY KEY, v text); " .
                "CREATE TABLE public.t_ins (id int PRIMARY KEY, v text); " .
                "CREATE TABLE public.t_none (id int PRIMARY KEY, v text); " .
                "SELECT spock.repset_create('rs_a'); SELECT spock.repset_create('rs_b'); " .
                "SELECT spock.repset_create('rs_ins', replicate_update := false, replicate_delete := false); " .
                "SELECT spock.repset_add_table('rs_a', 'public.t_a'); " .
                "SELECT spock.repset_add_table('rs_b', 'public.t_b'); " .
                "SELECT spock.repset_add_table('rs_ins', 'public.t_ins'); " .
                "SELECT pg_create_logical_replication_slot('peek', 'spock_output')");
psql_or_bail(1, "INSERT INTO public.t_a VALUES (1, 'a'); INSERT INTO public.t_b VALUES (1, 'b'); " .
                "INSERT INTO public.t_ins VALUES (1, 'i'); INSERT INTO public.t_none VALUES (1, 'n'); " .
                "UPDATE public.t_a SET v = 'a2'; UPDATE public.t_ins SET v = 'i2'; " .
                "DELETE FROM public.t_ins");

# The DML changes the slot yields with the given extra options, as
# "action relation" lines.
sub peek {
    my (@opts) = @_;
    my $opts = join(', ', map { "'$_'" }
        ('min_proto_version', '4', 'max_proto_version', '5', 'startup_params_format', '1',
         'proto_format', 'json', 'no_txinfo', 'true', @opts));
    return psql(1,
        "SELECT (data::json->>'action') || ' ' || (data::json->'relation'->>1) " .
        "FROM pg_logical_slot_peek_changes('peek', NULL, NULL, $opts) " .
        "WHERE CASE WHEN length(data) > 0 THEN data::json->>'action' END IN ('I', 'U', 'D')");
}

note('spock.replication_set_names');

my ($rc, $out, $err) = peek('spock.replication_set_names', 'rs_a');
is($rc, 0, 'decoding with one replication set succeeds');
is($out, "I t_a\nU t_a", 'only the changes of tables in that set come out');
($rc, $out) = peek('spock.replication_set_names', 'rs_a,rs_b');
is($out, "I t_a\nI t_b\nU t_a", 'two sets give the changes of both');
($rc, $out) = peek('spock.replication_set_names', 'rs_ins');
is($out, "I t_ins", 'an insert-only set gives neither the update nor the delete');
($rc, $out) = peek('spock.replication_set_names', 'default');
is($out, '', 'a set with no tables gives nothing');

note('spock.replicate_only_table');

($rc, $out) = peek('spock.replication_set_names', 'rs_b', 'spock.replicate_only_table', 'public.t_a');
is($out, "I t_a\nU t_a", 'replicate_only_table narrows the stream to that table, whatever the sets say');
($rc, $out) = peek('spock.replication_set_names', 'rs_a', 'spock.replicate_only_table', 'public.t_none');
is($out, "I t_none", 'even a table that is in no replication set');

note('an unknown replication set');

($rc, $out, $err) = peek('spock.replication_set_names', 'nope');
isnt($rc, 0, 'an unknown replication set is an error');
like($err, qr/replication set nope not found/, 'which names the set');

note('what a subscription asks for');

psql_or_bail(1, "SELECT pg_drop_replication_slot('peek')");
sub_create(2, 'sub_n2_n1', 1, repsets => ['rs_a'], sync_structure => 0, sync_data => 0);
my $walsender = "SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'walsender' AND query LIKE ";
ok(poll_query_until(1, $walsender . "'%\"spock.replication_set_names\" ''rs_a''%'", '1'),
   'the walsender was started with the subscribed set');
my $pid = apply_worker_pid(2, 'sub_n2_n1');
psql_or_bail(2, "SELECT spock.sub_add_repset('sub_n2_n1', 'rs_b')");
like(wait_for_apply_worker_restart(2, 'sub_n2_n1', $pid), qr/^\d+$/, 'the apply worker restarted');
ok(poll_query_until(1, $walsender . "'%\"spock.replication_set_names\" ''rs_a,rs_b''%'", '1'),
   'the new walsender was started with both sets');

destroy_cluster('teardown');
done_testing();
