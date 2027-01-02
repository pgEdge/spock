#!/usr/bin/env perl
#
# 208_sync_resync_under_load.pl - repeated table resyncs under a pgbench write load
#
# tier: daily
#
# A table resync copies the table from a snapshot of the slot while the
# apply worker keeps applying, then catches up to the apply worker's
# position.  Under a steady write load that catch-up used to fail during
# sync with a walsender timeout.  The test runs pgbench against the
# provider while it resyncs each pgbench table in turn, over and over,
# until pgbench ends, and asserts that every resync reaches the ready
# state with its sync worker alive, that the subscription is never
# disabled, and that the row counts of the tables match once the
# subscriber has caught up.  The load is set by PGBENCH_SCALE,
# PGBENCH_CLIENTS, PGBENCH_JOBS and PGBENCH_TIME (seconds, default 30).

use strict;
use warnings;
use lib 't';
use Test::More;
use Time::HiRes qw(usleep gettimeofday tv_interval);
use SpockTest qw(create_cluster destroy_cluster sub_create psql psql_or_bail
                 scalar_query poll_query_until system_or_bail pg_bin
                 node_port get_test_config scratch_dir);

my $PGBENCH_SCALE   = $ENV{PGBENCH_SCALE} // 1;
my $PGBENCH_CLIENTS = $ENV{PGBENCH_CLIENTS} // 5;
my $PGBENCH_JOBS    = $ENV{PGBENCH_JOBS} // 1;
my $PGBENCH_TIME    = $ENV{PGBENCH_TIME} // 30;
my $SYNC_TIMEOUT    = $ENV{SYNC_TIMEOUT} // 300;

create_cluster(2, 'two-node cluster');

my $config  = get_test_config();
my $host    = $config->{host};
my $dbname  = $config->{db_name};
my $db_user = $config->{db_user};
my @pgbench_tables = qw(pgbench_accounts pgbench_tellers pgbench_history);

# pgbench's tables are added to the default set by the cluster's DDL
# settings, so the subscription copies them.
system_or_bail(pg_bin() . '/pgbench', '-i', '-s', $PGBENCH_SCALE,
               '-h', $host, '-p', node_port(1), '-U', $db_user, $dbname);
sub_create(2, 'sub_n2_n1', 1, repsets => ['default', 'default_insert_only'],
           sync_structure => 1, sync_data => 1, timeout => $SYNC_TIMEOUT);

# The write load, in the background.  Its output goes to a file that is
# read once it has finished.
my $pgbench_out = scratch_dir('pgbench') . '/pgbench.out';
my $pgbench = fork();
die "fork failed: $!" unless defined $pgbench;
if ($pgbench == 0) {
    open(STDOUT, '>', $pgbench_out) or exit(1);
    open(STDERR, '>&', \*STDOUT);
    exec(pg_bin() . '/pgbench', '-T', $PGBENCH_TIME, '-j', $PGBENCH_JOBS,
         '-s', $PGBENCH_SCALE, '-c', $PGBENCH_CLIENTS,
         '-h', $host, '-p', node_port(1), '-U', $db_user, $dbname) or exit(1);
}
ok(poll_query_until(1,
    "SELECT EXISTS (SELECT 1 FROM pg_stat_activity WHERE query LIKE 'UPDATE pgbench%')",
    't', 60), 'pgbench writes to the provider');

# Resync one table and wait for it to be ready; a sync worker that
# disappears or a disabled subscription fails the attempt.
sub resync_and_wait {
    my ($tbl, $round) = @_;
    my $started = [gettimeofday()];
    my ($rc, $out, $err) = psql(2, "SELECT spock.sub_resync_table('sub_n2_n1', '$tbl')");
    if ($rc != 0) {
        fail("round $round: the resync of $tbl was requested");
        diag($err);
        return;
    }

    my $missed_worker = 0;
    while (1) {
        usleep(100_000);
        my $elapsed = tv_interval($started);
        if ($elapsed > $SYNC_TIMEOUT) {
            fail("round $round: $tbl is ready within ${SYNC_TIMEOUT}s");
            return;
        }

        # With exception_behaviour = sub_disable a failed change disables
        # the subscription, and no sync worker will ever finish the table.
        my $sub_status = scalar_query(2,
            "SELECT status FROM spock.sub_show_status() WHERE subscription_name = 'sub_n2_n1'");
        if ($sub_status eq 'disabled') {
            fail("round $round: the subscription stays enabled while $tbl syncs");
            return;
        }

        # Read the sync state and the worker in one statement.  The sync
        # worker is visible in pg_stat_activity, with its name, from the
        # moment it connects and sets the state only after that, so read in
        # two statements the state can run ahead of the worker: 'p' with no
        # worker is then the worker starting, not exiting.
        my $state_and_worker = scalar_query(2,
            "SELECT coalesce((SELECT sync_status::text FROM spock.local_sync_status " .
            "WHERE sync_relname = '$tbl'), '') || '|' || " .
            "(SELECT count(*)::text FROM pg_stat_activity WHERE application_name LIKE '%sync%')");
        my ($status, $workers) = split(/\|/, $state_and_worker, 2);
        $status //= '';
        my $running = ($workers // '0') ne '0';

        if ($status eq 'r') {
            pass(sprintf("round $round: $tbl is ready after %.1fs", tv_interval($started)));
            return;
        }
        elsif ($status eq 'i' || $status eq 'y') {
            # The worker is still starting, or done and not yet noticed by
            # the apply worker.
        }
        elsif (!$running) {
            # A worker is also absent for an instant between two sync
            # workers for this table; only two polls in a row without one
            # mean it is gone.
            if ($missed_worker++ >= 1) {
                fail("round $round: the sync worker of $tbl stays alive (state '$status')");
                return;
            }
        }
        else {
            $missed_worker = 0;
        }
    }
}

my $round = 1;
do {
    resync_and_wait($_, $round) for @pgbench_tables;
    $round++;
} while (scalar_query(1,
    "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'pgbench'") ne '0');

waitpid($pgbench, 0);
is($? >> 8, 0, 'pgbench ran to its end without error');
open(my $fh, '<', $pgbench_out) or die "cannot read $pgbench_out: $!";
note("pgbench: $_") while <$fh>;
close($fh);

psql_or_bail(1, "SELECT spock.wait_slot_confirm_lsn(NULL, NULL)");
pass('the subscriber caught up with the provider');

for my $tbl (@pgbench_tables) {
    my $provider   = scalar_query(1, "SELECT count(*) FROM $tbl");
    my $subscriber = scalar_query(2, "SELECT count(*) FROM $tbl");
    is($subscriber, $provider, "the row count of $tbl matches after the resyncs")
        or diag("the provider has $provider rows of $tbl, the subscriber $subscriber");
}

destroy_cluster('teardown');
done_testing();
