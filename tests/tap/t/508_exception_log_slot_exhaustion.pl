#!/usr/bin/env perl
#
# 508_exception_log_slot_exhaustion.pl - a full shared exception log must not wedge the instance
#
# tier: daily
#
# The exception log in shared memory has max_worker_processes entries for
# the whole instance, one per subscription name, and an entry is not given
# back when its subscription is dropped.  Once every entry is taken, the
# first BEGIN of a subscription with a new name raises "unable to find an
# empty exception log slot".  That error used to be raised with
# SpockCtx->lock held and outside any transaction, so nothing released the
# lock and every spock process of the instance blocked on it until the
# server was restarted.  The worker now releases the lock first and the
# error is class 53, so the worker exits and is restarted after
# spock.restart_delay_default.  The log is filled by subscriptions with new
# names, created and dropped one after the other, each applying one
# transaction.

use strict;
use warnings;
use lib 't';
use Test::More;
use Time::HiRes qw(time usleep);
use SpockTest qw(
    create_cluster destroy_cluster psql_or_bail scalar_query
    append_conf restart_node sub_create sub_drop wait_for_row
    poll_query_until log_offset log_since wait_for_log get_test_config
    stop_node
);

create_cluster(2, 'two-node cluster');
my $db_name = get_test_config()->{db_name};

# The log has one entry per background worker slot; keep it small so that
# few subscriptions fill it.
my $entries = 8;
append_conf(2, "max_worker_processes = $entries");
restart_node(2);
is(scalar_query(2, "SHOW max_worker_processes"), $entries,
    "n2 restarted with max_worker_processes = $entries");

psql_or_bail(1, "CREATE TABLE slot_tab (a int PRIMARY KEY)");
psql_or_bail(2, "CREATE TABLE slot_tab (a int PRIMARY KEY)");

# A worker creates its slot on n1 as it starts, and a row inserted before
# that is never sent.  Wait on n1 for the slot to stream: on n2,
# sub_show_status() would need SpockCtx->lock.
sub create_streaming_sub {
    my ($name) = @_;
    sub_create(2, $name, 1, sync_structure => 0, sync_data => 0, wait => 0);
    return poll_query_until(1,
        "SELECT count(*) = 1 FROM pg_replication_slots " .
        "WHERE slot_name = 'spk_${db_name}_n1_$name' AND active", 't', 60);
}

note('subscriptions with new names each take an entry');
my $filled = 0;
for my $k (1 .. $entries) {
    last unless create_streaming_sub("sub_fill_$k");
    psql_or_bail(1, "INSERT INTO slot_tab VALUES ($k)");
    last unless wait_for_row(2, 'slot_tab', "a = $k", 60);
    sub_drop(2, "sub_fill_$k");
    $filled++;
}
is($filled, $entries, "$entries subscriptions with new names applied a transaction each");

note('the next new name finds the log full');
my $off = log_offset(2);
ok(create_streaming_sub('sub_full'), 'the subscription with one name too many streams');
psql_or_bail(1, "INSERT INTO slot_tab VALUES (100)");
ok(wait_for_log(2, qr/unable to find an empty exception log slot/, $off, 60),
    'the first BEGIN reports that the exception log is full');
like(log_since(2, $off), qr/increase max_worker_processes/,
     'the error says how to get out of it');

note('the lock is released and the worker restarts');
# A manager takes SpockCtx->lock at least every spock.restart_delay_default
# (5 s by default), so a lock left held soon shows up as processes stuck on
# it.  A wait for a lock that is free is over at once: the same process
# seen waiting seconds apart is stuck.
my %waiting_since;
my $stuck = '';
my $deadline = time() + 12;
while (time() < $deadline && $stuck eq '') {
    my $pids = scalar_query(2,
        "SELECT string_agg(pid::text, ',' ORDER BY pid) FROM pg_stat_activity " .
        "WHERE wait_event_type = 'LWLock' AND wait_event = 'spock context lock'");
    my %now = map { $_ => 1 } grep { $_ ne '' } split(/,/, $pids // '');
    for my $pid (keys %now) {
        $waiting_since{$pid} //= time();
        $stuck = $pid if time() - $waiting_since{$pid} >= 3;
    }
    delete $waiting_since{$_} for grep { !$now{$_} } keys %waiting_since;
    usleep(500_000);
}
is($stuck, '', 'no process is stuck on SpockCtx->lock');
# ok() rather than like(): a failure would print the whole log.
ok(log_since(2, $off) =~ /SPOCK sub_full: transient resource error, will restart and retry/,
    'the worker exits to be restarted');

SKIP: {
    # sub_drop() takes SpockCtx->lock itself, and so does the teardown.
    # Stop n2 without waiting for its processes.
    if ($stuck ne '') {
        stop_node(2, mode => 'immediate');
        skip 'SpockCtx->lock is held for good', 1;
    }
    sub_drop(2, 'sub_full');
    pass('the subscription that found the log full can be dropped');
}

destroy_cluster('teardown');
done_testing();
