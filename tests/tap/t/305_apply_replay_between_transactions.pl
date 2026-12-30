#!/usr/bin/env perl
#
# 305_apply_replay_between_transactions.pl - replay mode is scoped to the transaction that failed
#
# tier: pr
#
# An ERROR raised in the apply worker between two remote transactions sends
# apply_work() into replay mode with an empty replay queue: handle_commit()
# reset the queue when the last transaction committed, so there is nothing
# to replay.  MyApplyWorker->use_try_block lives in the worker's shared
# memory slot rather than in per-transaction state, so it then belongs to
# whichever transaction the provider sends next, one that has never been
# attempted.  handle_begin() must catch that: the exception log entry
# carries the commit_lsn of the recorded failure, and an incoming
# transaction with another commit_lsn is not that failure, so replay mode
# is turned off and the entry dropped.  Left on under transdiscard or
# sub_disable, every action of the healthy transaction would run in a
# subtransaction that is rolled back unconditionally: nothing applied, and
# the exception policy firing on data that never failed.
#
# pg_cancel_backend() makes the window reachable from SQL: an idle apply
# worker sits in WaitLatchOrSocket() followed by CHECK_FOR_INTERRUPTS(),
# which is between remote transactions by construction, and the cancel
# raises 57014 there exactly once.  57014 is not a transient SQLSTATE, so it
# takes the replay path rather than the restart path: the worker stays up,
# carrying replay mode into the next transaction.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(
    create_cluster destroy_cluster
    psql_or_bail scalar_query sub_create set_guc
    wait_for_sub_status log_offset log_since wait_for_log
    sync_nodes apply_worker_pid restart_apply_worker
);

create_cluster(2, 'provider and subscriber cluster');

# Both modes discard the whole transaction on exception, so both turn a
# leaked replay pass into a transaction the subscriber never applies.
# discard is not covered: it commits each successful action, so a healthy
# transaction replayed under it still lands and there is nothing to see.
#
# "leaked" is what handle_commit() logs when it takes the branch guarded by
# !xact_had_exception && use_try_block && (TRANSDISCARD || SUB_DISABLE):
# a transaction that raised nothing, running under a use_try_block left on
# by an earlier failure.  The two modes word it differently.
my @modes = (
    { mode   => 'transdiscard',
      table  => 'replay_transdiscard',
      leaked => qr/Transaction discarded in TRANSDISCARD mode/ },
    { mode   => 'sub_disable',
      table  => 'replay_sub_disable',
      leaked => qr/Transaction failed, subscription will be disabled/ },
);

# Created before the subscription so that no DDL is replicated during the test.
for my $phase (@modes) {
    psql_or_bail($_, "CREATE TABLE $phase->{table} (id int PRIMARY KEY, val text)") for 1, 2;
}

sub_create(2, 'sub_n1_n2', 1, sync_structure => 0, sync_data => 0);
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 30),
   'subscription starts in replicating state');

for my $phase (@modes) {
    my $t    = $phase->{table};
    my $mode = $phase->{mode};
    note("exception_behaviour = $mode");

    # A restarted worker is sure to run under the new setting.
    set_guc(2, 'spock.exception_behaviour', $mode);
    restart_apply_worker(2, 'sub_n1_n2');
    ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 60),
       "$mode: apply worker restarted under the new exception_behaviour");

    # A clean transaction first: it leaves a commit_lsn behind in the
    # worker's exception log slot, which the incoming transaction is
    # compared against after the cancel.
    psql_or_bail(1, "INSERT INTO $t VALUES (1, 'before cancel')");
    ok(sync_nodes(1, 2), "$mode: apply worker drained and idle before the cancel");
    is(scalar_query(2, "SELECT count(*) FROM $t WHERE id = 1"), '1',
       "$mode: baseline transaction replicates");

    my $pid_before = apply_worker_pid(2, 'sub_n1_n2');
    like($pid_before, qr/^\d+$/, "$mode: found the apply worker ($pid_before)");

    my $offset = log_offset(2);
    is(scalar_query(2, "SELECT pg_cancel_backend($pid_before)"), 't',
       "$mode: cancel signal sent to the apply worker");
    ok(wait_for_log(2, qr/caught initial exception.*57014.*canceling statement due to user request/,
                    $offset, 30),
       "$mode: worker takes the replay path for the cancel");

    # It caught its own error rather than exiting, so it now sits in replay
    # mode with an empty queue.  Without that the rest proves nothing.
    is(apply_worker_pid(2, 'sub_n1_n2'), $pid_before,
       "$mode: worker stays up in replay mode after the cancel");

    # The transaction that must not be treated as the recorded failure.
    psql_or_bail(1, "INSERT INTO $t VALUES (2, 'after cancel')");
    ok(sync_nodes(1, 2), "$mode: worker consumes the stream past the next transaction");
    is(scalar_query(2, "SELECT count(*) FROM $t WHERE id = 2"), '1',
       "$mode: the next transaction applies");
    unlike(log_since(2, $offset), $phase->{leaked},
           "$mode: the transaction is not replayed as if it had failed");
    is(apply_worker_pid(2, 'sub_n1_n2'), $pid_before,
       "$mode: worker is not restarted by the healthy transaction");
    is(scalar_query(2, "SELECT count(*) FROM spock.exception_log WHERE table_name = '$t'"), '0',
       "$mode: nothing is logged to exception_log");
    is(scalar_query(2, "SELECT sub_enabled FROM spock.subscription WHERE sub_name = 'sub_n1_n2'"), 't',
       "$mode: subscription is not disabled");
    ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 30),
       "$mode: subscription stays in replicating state");
}

destroy_cluster('teardown');
done_testing();
