#!/usr/bin/env perl
#
# 011_core_monitoring_views.pl - the monitoring views, functions and report
#
# tier: pr
#
# spock.get_worker_status(), get_apply_stats(), get_events(),
# get_monitor_summary() and get_subscription_stats() read shared memory;
# the views worker_status, subscription_stats, subscription_status,
# events, slot_status, peer_status, lag_tracker, node_status and
# system_status join them with the catalogs, and spock.node_report() renders
# everything as text through spock.report_section().  The regression suite
# checks their columns on a healthy pair; this test drives what it cannot:
# a provider going down and coming back, a subscriber stopping its stream,
# a resync and a failed copy, a node restarted with a small event ring, and
# roles that are not superusers.
#
# The test drives two nodes wired both ways and asserts, in that order, the
# workers and slots each side reports, the counters a disconnect and a
# reconnect move, the events each side records, the sync counters of a
# resync and of a copy that fails, the event ring keeping the newest events
# once full, and what pg_monitor and a plain role may read.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(pg_major create_cluster cross_wire destroy_cluster psql psql_or_bail
                 psql_fails scalar_query set_guc stop_node start_node
                 restart_node poll_query_until sync_nodes wait_for_sub_status
                 apply_worker_pid);

create_cluster(2, 'two-node cluster');
cross_wire(2, ['n1', 'n2'], 'n1 and n2 subscribe to each other');

# cross_wire() names a subscription after the node it lives on, then its
# provider: sub_n2_n1 is n2's subscription to n1.
my $stats  = "spock.subscription_stats WHERE subscription_name = 'sub_n2_n1'";
my $status = "spock.subscription_status WHERE subscription_name = 'sub_n2_n1'";
my $slot   = scalar_query(2, "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n2_n1'");

sub is_true {
    my ($node, $query, $name) = @_;
    is(scalar_query($node, $query), 't', $name);
}

sub replicating {
    my ($node, $sub) = @_;
    return poll_query_until($node,
        "SELECT status = 'replicating' FROM spock.subscription_status " .
        "WHERE subscription_name = '$sub'", 't', 90);
}

sub reset_monitor {
    my ($node) = @_;
    psql_or_bail($node, "SELECT spock.reset_subscription_stats()");
    psql_or_bail($node, "SELECT spock.reset_events()");
}

# A resync can only start once the previous one has finished.
sub resync_when_ready {
    my ($node, $table) = @_;
    my $rc;
    for (1 .. 30) {
        $rc = psql($node, "SELECT spock.sub_resync_table('sub_n2_n1', '$table', true)");
        last if $rc == 0;
        sleep(1);   # the previous sync worker has not detached yet; nothing to poll but the call itself
    }
    return $rc;
}

ok(replicating(2, 'sub_n2_n1'), 'n2 replicates from n1');
ok(replicating(1, 'sub_n1_n2'), 'n1 replicates from n2');

# =============================================================================
# Workers, slots and peers on a healthy pair
# =============================================================================
note('workers');
is(scalar_query(2, "SELECT string_agg(worker_type, ',' ORDER BY worker_type) FROM spock.worker_status " .
                   "WHERE worker_status = 'running'"),
   'apply,manager,supervisor', 'worker_status lists the supervisor, the manager and the apply worker');
is(scalar_query(2, "SELECT subscription_name FROM spock.worker_status WHERE worker_type = 'apply'"),
   'sub_n2_n1', 'the apply worker is tied to its subscription');
is(scalar_query(2, "SELECT pid FROM spock.worker_status WHERE worker_type = 'apply'"),
   apply_worker_pid(2, 'sub_n2_n1'), 'worker_status reports the apply worker pid pg_stat_activity shows');
is(scalar_query(2, "SELECT database_id IS NULL FROM spock.get_worker_status() WHERE worker_type = 'supervisor'"),
   't', 'the supervisor belongs to no database');
is(scalar_query(2, "SELECT supervisor_pid = (SELECT pid FROM spock.get_worker_status() WHERE worker_type = 'supervisor') " .
                   "AND worker_slots_used <= worker_slots AND started_at <= now() FROM spock.get_monitor_summary()"),
   't', 'get_monitor_summary() agrees with the worker list');
is(scalar_query(2, "SELECT worker_pid || '/' || worker_subid || '/' || worker_status FROM spock.get_apply_worker_status()"),
   scalar_query(2, "SELECT pid || '/' || subscription_id || '/' || worker_status FROM spock.worker_status WHERE worker_type = 'apply'"),
   'get_apply_worker_status() is the 5.x view of the same apply worker');

note('slots and peers');
is(scalar_query(1, "SELECT active || '/' || (client_name = slot_name) || '/' || state FROM spock.slot_status " .
                   "WHERE slot_name = '$slot'"),
   'true/true/streaming', "slot_status on the provider shows n2's slot streaming to its subscriber");
is(scalar_query(1, "SELECT retained_wal_bytes >= 0 AND pending_wal_bytes >= 0 AND wal_status = 'reserved' " .
                   "FROM spock.slot_status WHERE slot_name = '$slot'"),
   't', 'slot_status reports the WAL the slot holds');
is(scalar_query(2, "SELECT node_name || '/' || is_local || '/' || coalesce(subscription_name, '-') || '/' || coalesce(subscription_status, '-') " .
                   "FROM spock.peer_status ORDER BY node_name"),
   'n1/false/sub_n2_n1/replicating' . 'n2/true/-/-',
   'peer_status lists n1 with its subscription and n2 as the local node');
psql_or_bail(1, "CREATE TABLE public.lag_probe (id int PRIMARY KEY)");
psql_or_bail(1, "INSERT INTO lag_probe VALUES (1)");
ok(sync_nodes(1, 2), 'n2 caught up with n1');
is(scalar_query(2, "SELECT origin_name || '->' || receiver_name FROM spock.lag_tracker WHERE origin_name = 'n1'"),
   'n1->n2', 'lag_tracker names the origin and the receiver');
is(scalar_query(2, "SELECT commit_lsn IS NOT NULL AND commit_timestamp IS NOT NULL AND replication_lag_bytes >= 0 " .
                   "FROM spock.lag_tracker WHERE origin_name = 'n1'"),
   't', 'lag_tracker reports the last commit applied from n1');
is(scalar_query(2, "SELECT subscriptions || '/' || subscriptions_enabled || '/' || subscriptions_replicating || '/' || apply_workers " .
                   "FROM spock.node_status"),
   '1/1/1/1', 'node_status counts one replicating subscription and one apply worker');

note('subscription counters');
my $subid = scalar_query(2, "SELECT sub_id FROM spock.subscription WHERE sub_name = 'sub_n2_n1'");
psql_or_bail(2, "SELECT spock.reset_subscription_stats($subid)");
SKIP: {
    skip 'spock.get_subscription_stats() needs PostgreSQL 18', 2 if pg_major() < 18;
    is(scalar_query(2, "SELECT confl_insert_exists || '/' || confl_update_missing || '/' || confl_delete_missing || '/' || (stats_reset IS NOT NULL) " .
                       "FROM spock.get_subscription_stats($subid)"),
       '0/0/0/true', 'get_subscription_stats() reads zero conflicts and a reset time after the reset');
    is(scalar_query(2, "SELECT confl_insert_exists || '/' || (stats_reset IS NULL) FROM spock.get_subscription_stats(0)"),
       '0/true', 'get_subscription_stats() of an unknown subscription reads zeros and no reset time');
}
psql_fails(2, "SELECT spock.reset_subscription_stats(0)", qr/./, 'reset_subscription_stats() refuses an unknown subscription');

# =============================================================================
# The DSN carries a password; the views never show it
# =============================================================================
note('password masking');
is_true(2, "SELECT provider_dsn LIKE '%password=********%' " .
           "AND provider_dsn NOT LIKE '%password=regression%' FROM $status",
        'subscription_status masks the provider password');
is_true(2, "SELECT dsn LIKE '%password=********%' " .
           "AND dsn NOT LIKE '%password=regression%' " .
           "FROM spock.peer_status WHERE node_name = 'n1'",
        'peer_status masks the password too');

# =============================================================================
# The provider goes down and comes back
# =============================================================================
note('provider down and back');
reset_monitor(2);
stop_node(1);

ok(poll_query_until(2, "SELECT provider_disconnects >= 1 AND worker_failures >= 1 FROM $stats", 't', 60),
   'the disconnect and the failed reconnect are counted');
is_true(2, "SELECT count(*) >= 1 FROM spock.events WHERE event_type = 'provider_disconnected'",
        'provider_disconnected is recorded');
# The first failure is the lost stream, whose message has no DSN.  The
# password can only leak from the reconnect attempt, so wait for that one.
ok(poll_query_until(2, "SELECT last_error_message LIKE 'could not connect to the postgresql server%' FROM $stats", 't', 60),
   'the failed reconnect is the last error');
is_true(2, "SELECT last_error_message LIKE '%password=X%' " .
           "AND last_error_message NOT LIKE '%password=regression%' FROM $stats",
        'the connection error shows the password masked');
is_true(2, "SELECT status <> 'replicating' FROM $status", 'the subscription no longer reads as replicating');
is(scalar_query(2, "SELECT subscriptions_replicating FROM spock.node_status"), '0',
   'node_status counts no replicating subscription');
is(scalar_query(2, "SELECT sync_worker_starts FROM $stats"), '0', 'no sync worker was involved');
is(scalar_query(2, "SELECT subscription_status FROM spock.peer_status WHERE node_name = 'n1'"),
   scalar_query(2, "SELECT status FROM $status"), 'peer_status shows the same status for the peer');

start_node(1);
ok(replicating(2, 'sub_n2_n1'), 'n2 replicates again once n1 is back');
is_true(2, "SELECT provider_connects >= 1 AND worker_starts >= 1 FROM $stats",
        'the reconnect and the worker restart are counted');
is_true(2, "SELECT count(*) >= 1 FROM spock.events WHERE event_type = 'provider_connected'",
        'provider_connected is recorded');

# =============================================================================
# The provider records the end of the stream when the subscriber goes away
# =============================================================================
note('stream stopped on the provider');
# n1's history starts at its restart above: one stream_started so far, and
# no stream_stopped, since nothing but a stream that ends records one.
my $started = scalar_query(1, "SELECT count(*) FROM spock.events WHERE event_type = 'stream_started'");
is(scalar_query(1, "SELECT count(*) FROM spock.events WHERE event_type = 'stream_stopped'"), '0',
   'no stream has stopped since the provider came back');
psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1')");
ok(poll_query_until(1, "SELECT count(*) = $started FROM spock.events WHERE event_type = 'stream_stopped' " .
                       "AND detail = 'slot $slot'", 't', 60),
   'stream_stopped is recorded on the provider when the subscriber stops');
ok(poll_query_until(1, "SELECT NOT active AND client_name IS NULL FROM spock.slot_status WHERE slot_name = '$slot'", 't', 60),
   'slot_status on the provider shows the slot inactive');
is(scalar_query(2, "SELECT status FROM $status"), 'disabled', 'subscription_status reads disabled');
psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1')");
ok(replicating(2, 'sub_n2_n1'), 'n2 replicates again once the subscription is enabled');
ok(poll_query_until(1, "SELECT active FROM spock.slot_status WHERE slot_name = '$slot'", 't', 60),
   'the slot is active again');

# =============================================================================
# A resync is a sync worker, not an apply worker restart
# =============================================================================
note('resync');
psql_or_bail(1, "CREATE TABLE public.mon_tbl (id int PRIMARY KEY, val text)");
ok(poll_query_until(2, "SELECT count(*) = 1 FROM pg_tables WHERE tablename = 'mon_tbl'", 't', 60),
   'mon_tbl arrived on n2');
psql_or_bail(1, "INSERT INTO mon_tbl SELECT i, 'row ' || i FROM generate_series(1, 20) i");
ok(poll_query_until(2, "SELECT count(*) = 20 FROM mon_tbl", 't', 60), 'its rows arrived on n2');

reset_monitor(2);
is(resync_when_ready(2, 'mon_tbl'), 0, 'resync of mon_tbl started');
psql_or_bail(2, "SELECT spock.table_wait_for_sync('sub_n2_n1', 'mon_tbl')");
ok(poll_query_until(2, "SELECT count(*) >= 1 FROM spock.events WHERE event_type = 'sync_finished'", 't', 60),
   'sync_finished is recorded');
is(scalar_query(2, "SELECT sync_worker_starts >= 1 FROM $stats"), 't', 'the sync worker start is counted');
is(scalar_query(2, "SELECT worker_starts FROM $stats"), '0', 'the apply worker did not restart');
is(scalar_query(2, "SELECT tables_synced FROM $stats"), '1', 'one table synced');

# =============================================================================
# A copy that fails is recorded for the table, with the reason
# =============================================================================
note('failed copy');
reset_monitor(2);
psql_or_bail(2, "SET spock.enable_ddl_replication = off; " .
                "ALTER TABLE mon_tbl ADD CONSTRAINT mon_tbl_no_copy CHECK (id < 0) NOT VALID");
is(resync_when_ready(2, 'mon_tbl'), 0, 'resync against the constraint started');
ok(poll_query_until(2, "SELECT count(*) >= 1 FROM spock.events WHERE event_type = 'sync_failed' " .
                       "AND detail LIKE 'table public.mon_tbl: %violates check constraint%'", 't', 60),
   'sync_failed names the table and the constraint');
is_true(2, "SELECT sync_worker_failures >= 1 AND sync_errors >= 1 FROM $stats",
        'the failure is counted against the sync worker');
is(scalar_query(2, "SELECT worker_failures FROM $stats"), '0', 'and not against the apply worker');
# The event comes from the sync worker that died; the next one marks the
# table failed.
ok(poll_query_until(2, "SELECT sync_status = 'failed' FROM spock.table_sync_status WHERE table_name = 'mon_tbl'", 't', 60),
   'the table is marked failed');

psql_or_bail(2, "SET spock.enable_ddl_replication = off; ALTER TABLE mon_tbl DROP CONSTRAINT mon_tbl_no_copy");
is(resync_when_ready(2, 'mon_tbl'), 0, 'resync without the constraint started');
psql_or_bail(2, "SELECT spock.table_wait_for_sync('sub_n2_n1', 'mon_tbl')");
is(scalar_query(2, "SELECT count(*) FROM mon_tbl"), '20', 'the rows are back');

# =============================================================================
# The event ring keeps the newest events once it is full
# =============================================================================
note('event ring');
is(scalar_query(2, "SELECT setting || '/' || context FROM pg_settings WHERE name = 'spock.event_history_size'"),
   '1024/postmaster', 'spock.event_history_size defaults to 1024 and needs a restart');
set_guc(2, 'spock.event_history_size', 32, restart => 1);
ok(replicating(2, 'sub_n2_n1'), 'n2 replicates after its restart');
is(scalar_query(2, "SELECT events_capacity FROM spock.get_monitor_summary()"), '32', 'the ring holds 32 events');

for (1 .. 25) {
    psql_or_bail(2, "SELECT spock.pause_apply_workers()");
    psql_or_bail(2, "SELECT spock.resume_apply_workers()");
}
is(scalar_query(2, "SELECT events_retained FROM spock.get_monitor_summary()"), '32', 'the ring is full');
is_true(2, "SELECT events_recorded >= 50 FROM spock.get_monitor_summary()", 'everything recorded is still counted');
is_true(2, "SELECT min(event_id) > 1 AND max(event_id) - min(event_id) + 1 = 32 FROM spock.events",
        'the oldest events were dropped and the rest are contiguous');
is(scalar_query(2, "SELECT count(*) FROM spock.get_events()"), '32', 'get_events() returns the retained events');
# The resumed workers may still be recording events of their own, so
# assert that nothing from before the reset survives rather than that the
# ring is empty at the instant it is read.
my $before_reset = scalar_query(2, "SELECT extract(epoch FROM clock_timestamp())");
psql_or_bail(2, "SELECT spock.reset_events()");
is(scalar_query(2, "SELECT count(*) FROM spock.events WHERE event_time < to_timestamp($before_reset)"),
   '0', 'reset_events() dropped every event recorded before it');

# =============================================================================
# The report
# =============================================================================
note('node_report()');
is_true(2, "SELECT count(*) > 10 FROM spock.node_report(5) AS line WHERE line LIKE '== % =='",
        'node_report() produces its sections');
is_true(2, "SELECT count(*) = 0 FROM spock.node_report(5) AS line WHERE line LIKE '(error:%'",
        'no section of the report fails for a superuser');
like(scalar_query(2, "SELECT line FROM spock.node_report(5) AS line LIMIT 1"),
     qr/^Spocknodereport:databaseregressionon\S+at\d{4}-\d{2}-\d{2}/,
     'the report header names the database, the host and the time');
is(scalar_query(2, "SELECT string_agg(line, '|') FROM spock.report_section('Sample', 'SELECT 1 AS one, ''x'' AS two') AS line"),
   '|==Sample==|one|two|----+----|1|x|(1row)',
   'report_section() renders a query as an aligned table');
is(scalar_query(2, "SELECT string_agg(line, '|') FROM spock.report_section('Broken', 'SELECT * FROM spock.no_such_view') AS line"),
   '|==Broken==|(error:relation"spock.no_such_view"doesnotexist)',
   'report_section() turns a failing query into one error line');

# =============================================================================
# A role without pg_monitor reads the WAL size
# =============================================================================
note('roles');
psql_or_bail(2, "CREATE ROLE mon_plain LOGIN");
psql_or_bail(2, "GRANT USAGE ON SCHEMA spock TO mon_plain");
my ($rc, $wal, $err) = psql(2, "SELECT spock.wal_size_bytes() > 0", user => 'mon_plain');
is($wal, 't', 'wal_size_bytes() works without pg_monitor');
($rc, my $denied, $err) = psql(2, "SELECT * FROM spock.get_system_info()", user => 'mon_plain');
like($err, qr/permission denied/, 'get_system_info() is not granted to a plain role');

# =============================================================================
# A role with pg_monitor and USAGE on the schema reads the views
# =============================================================================
psql_or_bail(2, "CREATE ROLE mon_role LOGIN");
psql_or_bail(2, "GRANT pg_monitor TO mon_role");
psql_or_bail(2, "GRANT USAGE ON SCHEMA spock TO mon_role");
sub as_monitor {
    my ($query) = @_;
    my ($rc, $out, $err) = psql(2, $query, user => 'mon_role');
    return $rc == 0 ? $out : $err;
}
is(as_monitor("SELECT subscriptions FROM spock.node_status"), '1', 'pg_monitor reads node_status');
# pg_monitor includes pg_read_all_settings, so the data directory is shown.
is(as_monitor("SELECT hostname IS NOT NULL AND data_directory IS NOT NULL FROM spock.system_status"), 't',
   'pg_monitor reads system_status, with the data directory');
is(as_monitor("SELECT status FROM spock.subscription_status WHERE subscription_name = 'sub_n2_n1'"),
   'replicating', 'pg_monitor reads subscription_status');
is(as_monitor("SELECT count(*) FROM spock.worker_status WHERE worker_type = 'apply'"), '1',
   'pg_monitor reads worker_status');
like(as_monitor("SELECT count(*) FROM spock.events"), qr/^\d+$/, 'pg_monitor reads events');
# The sections on spock.tables, lag_tracker, exception_log and resolutions
# are not part of the grant and show as one error line each; every function
# the report calls is.
is(as_monitor("SELECT count(*) FILTER (WHERE line LIKE '== % ==') > 10 " .
              "AND count(*) FILTER (WHERE line LIKE '(error: permission denied for function%') = 0 " .
              "FROM spock.node_report(5) AS line"), 't',
   'node_report() runs every function it calls for pg_monitor');
like(as_monitor("SELECT spock.reset_events()"), qr/permission denied/, 'pg_monitor cannot reset the events');
like(as_monitor("SELECT spock.reset_subscription_stats()"), qr/permission denied/,
     'pg_monitor cannot reset the subscription counters');

destroy_cluster('teardown');
done_testing();
