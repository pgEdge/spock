#!/usr/bin/env perl
#
# 010_core_channel_counters.pl - per-table tuple counters and their limits
#
# tier: pr
#
# The channel counters count the rows a node applies per subscription and
# table and the rows its output plugin sends.  spock.get_channel_stats()
# returns them raw, spock.channel_table_stats and
# spock.channel_summary_stats join them with the catalogs, and
# spock.subscription_stats carries the per-subscription sums.
# spock.channel_counters switches the collection off for new backends,
# spock.stats_max_entries bounds the shared hash table, and
# spock.get_monitor_summary() reports its capacity, use and whether it
# overflowed, which spock.reset_channel_stats() clears.
#
# The test drives a two-node cluster with a subscription n2 <- n1 and
# asserts the parameters' defaults and metadata, that the counters move by
# exactly the rows inserted, updated and deleted on both ends, that
# reset_channel_stats() clears them, that a worker started with
# spock.channel_counters off counts nothing, and that a hash table too
# small for the tables in use is reported full until it is reset.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster psql_or_bail scalar_query
                 set_guc reset_guc sub_create sync_nodes poll_query_until
                 wait_for_sub_status apply_worker_pid log_offset wait_for_log);

create_cluster(2, 'two-node cluster');

note('parameters and summary');
is(scalar_query(2, "SELECT setting || '/' || context FROM pg_settings WHERE name = 'spock.channel_counters'"),
   'on/backend', 'spock.channel_counters is on by default and set per backend');
is(scalar_query(2, "SELECT setting || '/' || context FROM pg_settings WHERE name = 'spock.stats_max_entries'"),
   '-1/postmaster', 'spock.stats_max_entries defaults to -1 and needs a restart');
is(scalar_query(2, "SELECT channel_stats_capacity = 1000 * current_setting('max_worker_processes')::int " .
                   "FROM spock.get_monitor_summary()"),
   't', 'the default capacity is 1000 entries per worker process');
is(scalar_query(2, "SELECT channel_stats_used || '/' || channel_stats_full FROM spock.get_monitor_summary()"),
   '0/false', 'no counters are in use on a fresh node');
is(scalar_query(2, "SELECT count(*) FROM spock.get_channel_stats()"), '0', 'get_channel_stats() is empty');

note('counters move with the rows applied and sent');
for my $t (qw(c1 c2 c3)) {
    psql_or_bail(1, "CREATE TABLE public.$t (id int PRIMARY KEY, v text)");
    psql_or_bail(2, "CREATE TABLE public.$t (id int PRIMARY KEY, v text)");
}
sub_create(2, 'sub_n2_n1', 1, repsets => ['default'], sync_structure => 0, sync_data => 0);
psql_or_bail(1, "SELECT spock.reset_channel_stats()");
psql_or_bail(2, "SELECT spock.reset_channel_stats()");

psql_or_bail(1, "INSERT INTO c1 VALUES (1, 'a'), (2, 'b'), (3, 'c')");
psql_or_bail(1, "UPDATE c1 SET v = v || '!' WHERE id IN (1, 2)");
psql_or_bail(1, "DELETE FROM c1 WHERE id = 3");
ok(sync_nodes(1, 2), 'the changes were applied on n2');

my $counts = "n_tup_ins || '/' || n_tup_upd || '/' || n_tup_del || '/' || n_conflict || '/' || n_dca";
is(scalar_query(2, "SELECT $counts FROM spock.channel_table_stats WHERE sub_name = 'sub_n2_n1' AND table_name = 'public.c1'"),
   '3/2/1/0/0', 'the subscriber counted 3 inserts, 2 updates and 1 delete on c1');
is(scalar_query(2, "SELECT $counts FROM spock.channel_summary_stats WHERE sub_name = 'sub_n2_n1'"),
   '3/2/1/0/0', 'channel_summary_stats sums them per subscription');
is(scalar_query(2, "SELECT n_tup_ins || '/' || n_tup_upd || '/' || n_tup_del FROM spock.subscription_stats " .
                   "WHERE subscription_name = 'sub_n2_n1'"),
   '3/2/1', 'subscription_stats carries the same sums');
is(scalar_query(2, "SELECT subid = (SELECT sub_id FROM spock.subscription WHERE sub_name = 'sub_n2_n1') " .
                   "AND relid = 'public.c1'::regclass FROM spock.get_channel_stats()"),
   't', 'get_channel_stats() keys the entry by subscription and relation');
is(scalar_query(1, "SELECT $counts FROM spock.channel_table_stats WHERE sub_name = '<output>' AND table_name = 'public.c1'"),
   '3/2/1/0/0', 'the provider counted what its output plugin sent, under <output>');
is(scalar_query(2, "SELECT channel_stats_used FROM spock.get_monitor_summary()"), '1',
   'one counter entry is in use on n2');

psql_or_bail(1, "INSERT INTO c2 VALUES (1, 'a')");
ok(sync_nodes(1, 2), 'a row in a second table was applied');
is(scalar_query(2, "SELECT string_agg(table_name || '=' || n_tup_ins, ',' ORDER BY table_name) " .
                   "FROM spock.channel_table_stats WHERE sub_name = 'sub_n2_n1'"),
   'public.c1=3,public.c2=1', 'each table has its own entry');
is(scalar_query(2, "SELECT channel_stats_used FROM spock.get_monitor_summary()"), '2',
   'two counter entries are in use');

note('reset_channel_stats() clears the counters');
psql_or_bail(2, "SELECT spock.reset_channel_stats()");
is(scalar_query(2, "SELECT count(*) FROM spock.get_channel_stats()"), '0', 'the entries are gone after the reset');
is(scalar_query(2, "SELECT n_tup_ins FROM spock.subscription_stats WHERE subscription_name = 'sub_n2_n1'"),
   '0', 'subscription_stats reads zero again');
psql_or_bail(1, "INSERT INTO c1 VALUES (4, 'd')");
ok(sync_nodes(1, 2), 'a row after the reset was applied');
is(scalar_query(2, "SELECT $counts FROM spock.channel_table_stats WHERE sub_name = 'sub_n2_n1' AND table_name = 'public.c1'"),
   '1/0/0/0/0', 'counting starts from zero after the reset');

note('spock.channel_counters off: a new apply worker counts nothing');
set_guc(2, 'spock.channel_counters', 'off');
# The parameter is per backend: the running worker keeps its value, a
# restarted one picks up the new one.
my $pid_before = apply_worker_pid(2, 'sub_n2_n1');
psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1')");
ok(wait_for_sub_status(2, 'sub_n2_n1', 'disabled'), 'the subscription is disabled');
psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1')");
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating'), 'the subscription is replicating again');
isnt(apply_worker_pid(2, 'sub_n2_n1'), $pid_before, 'a new apply worker serves it');
psql_or_bail(2, "SELECT spock.reset_channel_stats()");
psql_or_bail(1, "INSERT INTO c1 VALUES (5, 'e'), (6, 'f')");
ok(sync_nodes(1, 2), 'rows were applied by the new worker');
is(scalar_query(2, "SELECT count(*) FROM spock.get_channel_stats()"), '0',
   'nothing is counted with spock.channel_counters off');
is(scalar_query(2, "SELECT n_tup_ins FROM spock.subscription_stats WHERE subscription_name = 'sub_n2_n1'"),
   '0', 'subscription_stats shows zero rows for the subscription');
is(scalar_query(2, "SELECT count(*) FROM c1"), '5', 'the rows themselves were applied');

reset_guc(2, 'spock.channel_counters');
psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1')");
ok(wait_for_sub_status(2, 'sub_n2_n1', 'disabled'), 'the subscription is disabled again');
psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1')");
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating'), 'the subscription is replicating with counters on');
psql_or_bail(1, "INSERT INTO c1 VALUES (7, 'g')");
ok(sync_nodes(1, 2), 'a row was applied with counters on again');
is(scalar_query(2, "SELECT n_tup_ins FROM spock.channel_table_stats WHERE sub_name = 'sub_n2_n1' AND table_name = 'public.c1'"),
   '1', 'counting resumes once the parameter is on again');

note('spock.stats_max_entries bounds the hash table');
set_guc(2, 'spock.stats_max_entries', 2, restart => 1);
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 60), 'the subscription replicates after the restart');
is(scalar_query(2, "SELECT channel_stats_capacity || '/' || channel_stats_used || '/' || channel_stats_full " .
                   "FROM spock.get_monitor_summary()"),
   '2/0/false', 'the capacity is 2 entries and the table is empty after the restart');

my $off = log_offset(2);
psql_or_bail(1, "INSERT INTO c1 VALUES (8, 'h'); INSERT INTO c2 VALUES (2, 'b'); INSERT INTO c3 VALUES (1, 'a')");
ok(sync_nodes(1, 2), 'rows in three tables were applied');
is(scalar_query(2, "SELECT channel_stats_used || '/' || channel_stats_full FROM spock.get_monitor_summary()"),
   '2/true', 'the third table does not fit and the table is reported full');
is(scalar_query(2, "SELECT count(*) FROM spock.get_channel_stats()"), '2', 'only two tables are counted');
ok(wait_for_log(2, qr/channel counter hash table full/, $off), 'the overflow is logged');
is(scalar_query(2, "SELECT count(*) FROM c3"), '1', 'the uncounted row was still applied');

psql_or_bail(2, "SELECT spock.reset_channel_stats()");
is(scalar_query(2, "SELECT channel_stats_used || '/' || channel_stats_full FROM spock.get_monitor_summary()"),
   '0/false', 'reset_channel_stats() empties the table and clears the full flag');
psql_or_bail(1, "INSERT INTO c3 VALUES (2, 'b')");
ok(sync_nodes(1, 2), 'a row was applied after the reset');
is(scalar_query(2, "SELECT table_name || '=' || n_tup_ins FROM spock.channel_table_stats WHERE sub_name = 'sub_n2_n1'"),
   'public.c3=1', 'counting starts again after the overflow was cleared');

reset_guc(2, 'spock.stats_max_entries', no_reload => 1);
destroy_cluster('teardown');
done_testing();
