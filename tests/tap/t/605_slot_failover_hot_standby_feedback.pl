#!/usr/bin/env perl
#
# 605_slot_failover_hot_standby_feedback.pl - the worker follows hot_standby_feedback
#
# tier: pr
#
# The spock_failover_slots worker can only synchronize slots to a standby
# whose hot_standby_feedback is on, since the copies need the primary to
# keep the catalog rows they pin.  With the setting off the worker must
# sleep, not fail: it used to raise "cannot synchronize replication slot
# positions because hot_standby_feedback is off" on every pass and be
# restarted by the postmaster every minute.  When the setting is turned on
# and the configuration reloaded, the worker wakes, starts synchronizing
# and the primary's slot appears on the standby.
#
# The worker exists on PostgreSQL 17 and older only; PostgreSQL 18 uses
# native slot synchronization.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster create_standby pg_major
                 psql_or_bail scalar_query set_guc poll_query_until
                 log_offset log_matches wait_for_log);

plan skip_all => 'the spock_failover_slots worker is not used on PostgreSQL 18 and later'
    if pg_major() >= 18;

create_cluster(1, 'one node');

# The worker passes every 100ms when it is not synchronizing, so its
# reaction to the reload is quick.  Synchronization is attempted only once
# the walreceiver streams through a slot of its own, which create_standby
# sets up.
create_standby(1, name => 'sb1',
               conf => "hot_standby_feedback = off\nspock.failover_slots_naptime = 100ms\n");

# ---------------------------------------------------------------------------
note('with hot_standby_feedback off the worker sleeps');
# ---------------------------------------------------------------------------
ok(wait_for_log('sb1', qr/starting spock_failover_slots replica worker/, 0, 30),
   'the worker started on the standby');
ok(poll_query_until('sb1', "SELECT status FROM pg_stat_wal_receiver", 'streaming', 30),
   'the standby streams from the primary');
# Negative checks below count from here, so that a log left over from an
# earlier run in the same TESTLOGDIR cannot fail them.
my $start = log_offset('sb1');

# A slot for the worker to copy.  It is created only now, after the base
# backup, so that its restart_lsn lies beyond the redo pointer the standby
# reserves for the copy: the worker keeps a copy temporary until the
# primary's slot has passed that point, and nothing consumes this slot to
# move it.
psql_or_bail(1, "SELECT pg_create_logical_replication_slot('hsf_slot', 'spock_output')");
my $worker_pid = scalar_query('sb1',
    "SELECT pid FROM pg_stat_activity WHERE application_name = 'spock_failover_slots worker'");
like($worker_pid, qr/^\d+$/, "the worker is running as pid $worker_pid");

# An error that must not appear can only be ruled out after the worker has
# had passes with the walreceiver connected; there is nothing to poll for,
# so give it several of its one-second passes.
sleep(5);
is(log_matches('sb1', qr/cannot synchronize replication slot positions because hot_standby_feedback is off/, $start),
   0, 'the worker did not raise an error about hot_standby_feedback');
is(log_matches('sb1', qr/starting replication slot synchronization from primary/, $start),
   0, 'and did not try to synchronize');
is(scalar_query('sb1', "SELECT count(*) FROM pg_replication_slots WHERE slot_name = 'hsf_slot'"),
   '0', 'the primary slot has no copy on the standby yet');

# ---------------------------------------------------------------------------
note('hot_standby_feedback turned on and reloaded');
# ---------------------------------------------------------------------------
my $off = log_offset('sb1');
set_guc('sb1', 'hot_standby_feedback', 'on');
ok(wait_for_log('sb1', qr/starting replication slot synchronization from primary/, $off, 30),
   'the worker started synchronizing after the reload');
ok(poll_query_until('sb1', "SELECT count(*) FROM pg_replication_slots
                            WHERE slot_name = 'hsf_slot' AND NOT temporary", '1', 120),
   'the primary slot was copied to the standby');
# "slot synchronization from primary now active" is logged only when a
# pass follows one that found the walreceiver's feedback not sent yet, so it
# is not something to wait for; the copy's creation is.
ok(wait_for_log('sb1', qr/created replication slot "hsf_slot" on the standby/, $off, 30),
   'the worker reports that it created the copy');
is(scalar_query('sb1',
    "SELECT pid FROM pg_stat_activity WHERE application_name = 'spock_failover_slots worker'"),
   $worker_pid, 'the same worker process did it all, it was never restarted');

# ---------------------------------------------------------------------------
note('hot_standby_feedback turned off again');
# ---------------------------------------------------------------------------
set_guc('sb1', 'hot_standby_feedback', 'off');
# A pass that began before the reload may still log its start, so give the
# worker a moment to see the new setting before counting from here.  Then,
# again, there is nothing to poll for but the absence of a pass over a few
# seconds.
sleep(1);
$off = log_offset('sb1');
sleep(3);
is(log_matches('sb1', qr/starting replication slot synchronization from primary/, $off),
   0, 'the worker stopped synchronizing once the setting was off');
is(log_matches('sb1', qr/cannot synchronize replication slot positions/, $off),
   0, 'and raised no error');
is(scalar_query('sb1', "SELECT count(*) FROM pg_replication_slots
                        WHERE slot_name = 'hsf_slot' AND NOT temporary"),
   '1', 'the persistent copy is kept');

psql_or_bail(1, "SELECT pg_drop_replication_slot('hsf_slot')");
destroy_cluster('teardown');
done_testing();
