#!/usr/bin/env perl
#
# 120_repset_create_alter_drop.pl - repset_create(), repset_alter(), repset_drop()
#
# tier: pr
#
# A replication set names what a provider publishes and which operations
# (insert, update, delete, truncate) it publishes for the tables in it.
# repset_create() makes one with those flags, repset_alter() changes the
# flags of a live set, and repset_drop() removes it.  The test creates sets
# on a provider with a subscriber attached and asserts the catalog row and
# the replication_set_status view, that the flags decide which operations
# reach the subscriber, that altered flags apply once the subscription
# reconnects (the walsender keeps a per-table copy of the flags for the
# life of its connection), the refusals (bad name, duplicate, unknown set),
# and what dropping a set a live subscription uses does to that
# subscription and how it recovers: the set must leave the subscription
# before the walsender gets past the deleted catalog row, and can be added
# back once it exists again.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster
                 psql_or_bail psql_fails scalar_query query_rows sub_create
                 wait_for_sub_status wait_for_row poll_query_until sync_nodes
                 apply_worker_pid wait_for_apply_worker_restart log_offset wait_for_log);

create_cluster(2, 'two-node cluster, DDL replication off',
               extra_conf => "spock.enable_ddl_replication = off\nspock.include_ddl_repset = off");

for my $n (1, 2) {
    psql_or_bail($n, "CREATE TABLE public.rt (id int PRIMARY KEY, v text)");
}

note('repset_create');

my $set_id = scalar_query(1, "SELECT spock.repset_create('rs_full')");
like($set_id, qr/^\d+$/, 'repset_create returns the set id');
is(scalar_query(1, "SELECT format('%s|%s|%s|%s|%s', set_name, replicate_insert, replicate_update, " .
                   "replicate_delete, replicate_truncate) FROM spock.replication_set WHERE set_id = $set_id"),
   'rs_full|t|t|t|t', 'a set replicates every operation by default');
psql_or_bail(1, "SELECT spock.repset_create('rs_ins', replicate_update := false, replicate_delete := false)");
is(scalar_query(1, "SELECT format('%s|%s|%s|%s', replicate_insert, replicate_update, replicate_delete, " .
                   "replicate_truncate) FROM spock.replication_set WHERE set_name = 'rs_ins'"),
   't|f|f|t', 'repset_create stores the flags it is given');
is(scalar_query(1, "SELECT format('%s|%s|%s', table_count, sequence_count, subscription_count) " .
                   "FROM spock.replication_set_status WHERE set_name = 'rs_full'"),
   '0|0|0', 'replication_set_status shows an empty, unsubscribed set');

psql_fails(1, "SELECT spock.repset_create('rs_full')", qr/already exists/,
           'creating a set twice is refused');
psql_fails(1, "SELECT spock.repset_create('')", qr/replication set name cannot be empty/,
           'an empty set name is refused');

note('the flags decide what reaches the subscriber');

psql_or_bail(1, "SELECT spock.repset_add_table('rs_full', 'public.rt')");
sub_create(2, 'sub_n2_n1', 1, repsets => ['rs_full'], sync_structure => 0, sync_data => 0);
is(scalar_query(1, "SELECT table_count FROM spock.replication_set_status WHERE set_name = 'rs_full'"),
   '1', 'replication_set_status counts the table');

psql_or_bail(1, "INSERT INTO public.rt VALUES (1, 'a'), (2, 'b')");
ok(wait_for_row(2, 'public.rt', 'id = 2'), 'inserts replicate');
psql_or_bail(1, "UPDATE public.rt SET v = 'a2' WHERE id = 1; DELETE FROM public.rt WHERE id = 2");
ok(sync_nodes(1, 2), 'the subscriber caught up');
is(scalar_query(2, "SELECT string_agg(id || ':' || v, ',' ORDER BY id) FROM public.rt"), '1:a2',
   'updates and deletes replicate');

note('repset_alter on a live set');

is(scalar_query(1, "SELECT spock.repset_alter('rs_full', replicate_update := false, replicate_delete := false)"),
   $set_id, 'repset_alter returns the set id');
is(scalar_query(1, "SELECT format('%s|%s|%s|%s', replicate_insert, replicate_update, replicate_delete, " .
                   "replicate_truncate) FROM spock.replication_set WHERE set_id = $set_id"),
   't|f|f|t', 'only the flags given were changed');
# The walsender keeps the flags it read for a table when it first saw it,
# so the change shows once the subscription reconnects.
sub reconnect {
    my $pid = apply_worker_pid(2, 'sub_n2_n1');
    psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1', true)");
    psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1', true)");
    like(wait_for_apply_worker_restart(2, 'sub_n2_n1', $pid), qr/^\d+$/,
         'the subscription reconnected with the altered flags');
}
reconnect();
psql_or_bail(1, "INSERT INTO public.rt VALUES (3, 'c'); UPDATE public.rt SET v = 'a3' WHERE id = 1; " .
                "DELETE FROM public.rt WHERE id = 3; INSERT INTO public.rt VALUES (4, 'd')");
ok(wait_for_row(2, 'public.rt', 'id = 4'), 'inserts still replicate');
is(scalar_query(2, "SELECT string_agg(id || ':' || v, ',' ORDER BY id) FROM public.rt"), '1:a2,3:c,4:d',
   'the update and the delete were not replicated');

psql_or_bail(1, "SELECT spock.repset_alter('rs_full', replicate_update := true, replicate_delete := true)");
reconnect();
psql_or_bail(1, "UPDATE public.rt SET v = 'a4' WHERE id = 1; DELETE FROM public.rt WHERE id = 4");
ok(sync_nodes(1, 2), 'the subscriber caught up');
is(scalar_query(2, "SELECT string_agg(id || ':' || v, ',' ORDER BY id) FROM public.rt"), '1:a4,3:c',
   'updates and deletes replicate again once the flags are back');
psql_or_bail(1, "TRUNCATE public.rt");
ok(poll_query_until(2, "SELECT count(*) FROM public.rt", '0'), 'truncate replicates');
psql_or_bail(1, "SELECT spock.repset_alter('rs_full', replicate_truncate := false)");
psql_or_bail(1, "INSERT INTO public.rt VALUES (5, 'e')");
ok(wait_for_row(2, 'public.rt', 'id = 5'), 'a row to truncate arrived');
psql_or_bail(1, "TRUNCATE public.rt; INSERT INTO public.rt VALUES (6, 'f')");
ok(wait_for_row(2, 'public.rt', 'id = 6'), 'the row after the truncate arrived');
is(scalar_query(2, "SELECT count(*) FROM public.rt"), '2', 'the truncate itself was not replicated');
psql_fails(1, "SELECT spock.repset_alter('nope', replicate_insert := false)", qr/replication set nope not found/,
           'altering an unknown set is refused');

note('repset_drop');

psql_fails(1, "SELECT spock.repset_drop('nope')", qr/replication set nope not found/,
           'dropping an unknown set is refused');
is(scalar_query(1, "SELECT spock.repset_drop('nope', true)"), 'f',
   'repset_drop with ifexists returns false for an unknown set');
is(scalar_query(1, "SELECT spock.repset_drop('rs_ins')"), 't', 'repset_drop returns true');
is(scalar_query(1, "SELECT count(*) FROM spock.replication_set WHERE set_name = 'rs_ins'"), '0',
   'the set row is gone');

note('dropping a set a live subscription uses');

my $off1 = log_offset(1);
is(scalar_query(1, "SELECT spock.repset_drop('rs_full')"), 't', 'the subscribed set can be dropped');
is(scalar_query(1, "SELECT count(*) FROM spock.replication_set_table WHERE set_id = $set_id"), '0',
   'its table memberships went with it');
ok(wait_for_log(1, qr/replication set "rs_full" used by this connection was deleted/, $off1, 60),
   'the walsender stops when its set is deleted');
ok(wait_for_sub_status(2, 'sub_n2_n1', 'down', 60),
   'the subscription is down while the set does not exist');

# A set made again under the same name gets the same id, so a reconnecting
# walsender trips on the deleted row again until the subscription stops
# asking for the set.
psql_or_bail(2, "SELECT spock.sub_remove_repset('sub_n2_n1', 'rs_full')");
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 60),
   'the subscription comes back once it no longer asks for the dropped set');
ok(sync_nodes(1, 2), 'and gets past the deleted catalog row');
psql_or_bail(1, "SELECT spock.repset_create('rs_full'); SELECT spock.repset_add_table('rs_full', 'public.rt')");
my $pid = apply_worker_pid(2, 'sub_n2_n1');
psql_or_bail(2, "SELECT spock.sub_add_repset('sub_n2_n1', 'rs_full')");
like(wait_for_apply_worker_restart(2, 'sub_n2_n1', $pid), qr/^\d+$/,
     'the recreated set can be added back to the subscription');
psql_or_bail(1, "INSERT INTO public.rt VALUES (7, 'g')");
ok(wait_for_row(2, 'public.rt', 'id = 7'), 'rows replicate through the recreated set');

destroy_cluster('teardown');
done_testing();
