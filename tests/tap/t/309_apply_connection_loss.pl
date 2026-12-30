#!/usr/bin/env perl
#
# 309_apply_connection_loss.pl - the apply worker exits cleanly when the provider connection dies
#
# tier: pr
#
# When the upstream connection dies the apply worker must classify the
# error as a connection failure (sqlerrcode, or PQstatus == CONNECTION_BAD
# as the fallback), clear its session replication origin so that the
# on-exit progress flush cannot advance the origin to an in-flight commit,
# log "connection error during apply, exiting via rethrow" and return from
# apply_work() instead of re-entering the stream with stale libpq state.
# Re-entering used to fail on the closed socket (on Linux epoll_ctl() on
# the dead fd, on macOS a second "connection to other side has died") and
# surfaced as "error during exception handling".  The walsender is killed
# with SIGKILL so libpq sees a raw EOF without a CopyDone; that also
# crashes the provider postmaster, which restarts on its own.  The test
# covers an idle worker, then a worker that is inside its apply_delay sleep
# with a transaction in flight: that transaction must still arrive after
# the reconnect, and the worker must not die on an assertion while it exits.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(
    create_cluster destroy_cluster
    psql_or_bail scalar_query sub_create set_guc sync_nodes
    wait_for_sub_status wait_for_row poll_query_until
    log_offset log_since wait_for_log
    apply_worker_pid walsender_pid
);

create_cluster(2, 'provider and subscriber cluster');

# transdiscard is the behaviour under which a misclassified connection
# error would do the most visible damage (transactions discarded).
set_guc(2, 'spock.exception_behaviour', 'transdiscard');

psql_or_bail($_, "CREATE TABLE conn_loss (id serial PRIMARY KEY, val text)") for 1, 2;
sub_create(2, 'sub_n1_n2', 1, sync_structure => 0, sync_data => 0);
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 30), 'subscription is replicating');
my $slot = scalar_query(2, "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n1_n2'");
my $stats = "FROM spock.subscription_stats WHERE subscription_name = 'sub_n1_n2'";

# Kill the walsender serving the subscription with SIGKILL and return the
# log offset taken just before.
sub kill_walsender {
    my $ws = walsender_pid(1, $slot);
    BAIL_OUT("no streaming walsender for $slot on n1") unless $ws =~ /^\d+$/;
    my $off = log_offset(2);
    kill('KILL', $ws) or BAIL_OUT("could not SIGKILL walsender $ws");
    return $off;
}

# The assertions shared by both cases, on the subscriber log since $off.
sub check_clean_exit {
    my ($off, $tag) = @_;
    ok(wait_for_log(2, qr/connection error during apply, exiting via rethrow/, $off, 60),
       "$tag: the worker logs the clean exit on connection error");
    my $log = log_since(2, $off);
    like($log, qr/data stream ended|connection to other side has died/,
         "$tag: the connection failure is reported");
    unlike($log, qr/error during exception handling/,
           "$tag: no second error from re-entering the stream with a dead connection");
    SKIP: {
        skip 'epoll_ctl() is Linux-specific', 1 unless $^O eq 'linux';
        unlike($log, qr/epoll_ctl\(\) failed/, "$tag: no epoll_ctl() error on the closed socket");
    }
    unlike($log, qr/TRAP:|was terminated by signal 6/, "$tag: the worker did not abort on an assertion");
    unlike($log, qr/Transaction discarded in TRANSDISCARD mode/,
           "$tag: no transaction was discarded as an exception");
}

note('baseline');

# Many small commits so the worker has state behind it when the link dies.
psql_or_bail(1, join("\n", map { "INSERT INTO conn_loss (val) VALUES ('pre_$_');" } 1 .. 100));
ok(sync_nodes(1, 2), 'baseline rows applied');
is(scalar_query(2, "SELECT count(*) FROM conn_loss"), '100', 'baseline 100 rows on the subscriber');

note('connection loss while the worker is idle');

my $off = kill_walsender();
check_clean_exit($off, 'idle');
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 60), 'idle: subscription replicating again');
ok(poll_query_until(2, "SELECT provider_disconnects >= 1 $stats"), 'idle: the disconnect is counted');

psql_or_bail(1, join("\n", map { "INSERT INTO conn_loss (val) VALUES ('post_$_');" } 101 .. 150));
ok(sync_nodes(1, 2, undef, 60), 'idle: rows written after the reconnect are applied');
is(scalar_query(2, "SELECT count(*) || '/' || max(id) FROM conn_loss"),
   scalar_query(1, "SELECT count(*) || '/' || max(id) FROM conn_loss"),
   'idle: row count and max(id) match the provider');

note('connection loss with a transaction in flight during apply_delay');

# With apply_delay the worker sits in handle_begin()'s sleep between the
# BEGIN it has read and the first change, a remote transaction in flight.
# sub_alter_options restarts the worker so the new delay applies.
my $pid = apply_worker_pid(2, 'sub_n1_n2');
psql_or_bail(2, q{SELECT spock.sub_alter_options('sub_n1_n2', '{"apply_delay": "5 seconds"}')});
ok(poll_query_until(2, "SELECT count(*) = 0 FROM pg_stat_activity WHERE pid = $pid", 't', 30),
   'in flight: the worker restarted with the delay');
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 60), 'in flight: subscription replicating');

$off = log_offset(2);
psql_or_bail(1, "INSERT INTO conn_loss (val) VALUES ('inflight')");
# handle_begin() logs the commit timestamp before it starts the delay.
ok(wait_for_log(2, qr/current commit ts is:/, $off, 30), 'in flight: the worker has read the BEGIN');
is(scalar_query(2, "SELECT count(*) FROM conn_loss WHERE val = 'inflight'"), '0',
   'in flight: the transaction is still held back');

$off = kill_walsender();
check_clean_exit($off, 'in flight');
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 60), 'in flight: subscription replicating again');
ok(wait_for_row(2, 'conn_loss', "val = 'inflight'", 60),
   'in flight: the transaction that was in flight arrives after the reconnect');

psql_or_bail(1, "INSERT INTO conn_loss (val) VALUES ('post_recovery')");
ok(wait_for_row(2, 'conn_loss', "val = 'post_recovery'", 60), 'in flight: a later row arrives too');
is(scalar_query(2, "SELECT count(*) || '/' || max(id) FROM conn_loss"),
   scalar_query(1, "SELECT count(*) || '/' || max(id) FROM conn_loss"),
   'in flight: row count and max(id) match the provider');
is(scalar_query(2, "SELECT count(*) FROM spock.exception_log"), '0',
   'no exception was logged by either connection loss');

destroy_cluster('teardown');
done_testing();
