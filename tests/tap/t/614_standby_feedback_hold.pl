#!/usr/bin/env perl
#
# 614_standby_feedback_hold.pl - the apply worker's feedback waits for its synchronous standby
#
# tier: daily
#
# A subscriber with a synchronous physical standby must not tell the
# provider that a commit is flushed before the standby has it: the
# provider would move its slot past a change that a failover of the
# subscriber loses.  The apply worker therefore holds its feedback until
# the standby flushed the local commit, as synchronous_standby_names asks
# for it (FIRST n, ANY n, a wildcard).  The feedback carries positions of
# the provider's WAL; it once carried the subscriber's own commit LSN,
# which poisoned the provider's slot (the two WAL streams are unrelated),
# and the hold once let a change through after an apply worker restart
# (GitHub issue #636).  A subscriber of another node named next to the
# standby is no failover target, and the hold waits for the standby alone.
#
# n1 publishes to n2, which has physical standbys s1 and s2.  Standbys are
# frozen (SIGSTOP on the walreceiver) or stopped, a change from n1 is
# applied on n2, and the provider's slot is checked for passing it:
#
#   s1 healthy                           passes, with a provider-side LSN
#   s1 frozen                            held, also across an apply restart
#   A flushed on n2, then B unflushed    the release reports A, not B
#   ANY 2 (s1, s2), both healthy         passes
#   FIRST 1 (s1, s2), s1 frozen          held: s1 is the standby that counts
#   ANY 1 (s1, s2), s1 frozen            passes: s2 is enough
#   ANY 2 (s1, s2), s1 frozen            held: two are needed
#   ANY 2 (*), s2 stopped                held: one standby is too few
#   s1 and a subscriber of n2 named      held for s1 alone
#
# Last, n2 stops and s1 is promoted: every row n1 committed is there.

use strict;
use warnings;
use lib 't';
use Test::More;
use Time::HiRes qw(usleep);
use SpockTest qw(create_cluster destroy_cluster create_standby stop_standby
                 promote_standby stop_node psql psql_or_bail scalar_query
                 sub_create set_guc reset_guc poll_query_until wait_for_row
                 apply_worker_pid standby_walreceiver_pid get_test_config);

my $db = get_test_config()->{db_name};
my %frozen;    # standby name => walreceiver pid while stopped
my $walwriter; # n2's walwriter pid while stopped
my $cluster_up = 1;

# Resume what is frozen and do not leave n2 waiting for a standby while the
# cluster is taken down.
END {
    local $?;
    kill('CONT', $_) for grep { $_ } values %frozen, $walwriter;
    psql(2, "ALTER SYSTEM RESET synchronous_standby_names; SELECT pg_reload_conf()")
        if $cluster_up;
}

sub freeze {
    my ($name) = @_;
    my $pid = standby_walreceiver_pid($name, 30);
    die "standby $name has no walreceiver" unless $pid =~ /^\d+$/;
    kill('STOP', $pid);
    $frozen{$name} = $pid;
}
sub thaw {
    my ($name) = @_;
    kill('CONT', delete $frozen{$name}) if $frozen{$name};
}

# Wait until the provider has received $n further feedback messages from
# the subscriber's apply worker, so that a slot which stays put has been
# offered several chances to advance.
sub wait_feedback_cycles {
    my ($n) = @_;
    my $last = scalar_query(1, "SELECT max(reply_time) FROM pg_stat_replication");
    my $seen = 0;
    for (1 .. 120) {
        my $t = scalar_query(1, "SELECT max(reply_time) FROM pg_stat_replication");
        if ($t ne $last) { $last = $t; $seen++ }
        return 1 if $seen >= $n;
        usleep(500_000);
    }
    return 0;
}

create_cluster(2, 'two nodes');

# A short keepalive interval on the provider (the walsender asks for a
# reply every wal_sender_timeout / 2), so that feedback cycles pass quickly.
set_guc(1, 'wal_sender_timeout', '4s');

psql_or_bail(1, "CREATE TABLE hold_t (id int PRIMARY KEY, v text)");
sub_create(2, 'sub_n2_n1', 1);
my $slot_where = "slot_type = 'logical' AND slot_name LIKE 'spk_${db}_n1_%'";

# The provider's slot has reached $lsn.
sub slot_reached {
    my ($lsn, $timeout) = @_;
    return poll_query_until(1, "SELECT bool_and(confirmed_flush_lsn >= '$lsn'::pg_lsn)
                                FROM pg_replication_slots WHERE $slot_where", 't', $timeout);
}
# The end position on n1 of the last transaction n2 applied.
sub last_applied_lsn {
    my $lsn = scalar_query(2, "SELECT max(remote_lsn) FROM pg_replication_origin_status
                               WHERE external_id <> ''");
    die "no origin position: $lsn" unless $lsn =~ m{^[0-9A-F]+/[0-9A-F]+$}i;
    return $lsn;
}

my $row = 0;
# Apply one change from n1 on n2 and return its end position on n1.
sub apply_change {
    $row++;
    psql_or_bail(1, "INSERT INTO hold_t VALUES ($row, 'row $row')");
    wait_for_row(2, 'hold_t', "id = $row", 30) or die "row $row was not applied on n2";
    return last_applied_lsn();
}
# Apply one change and report whether the provider's slot passes it within
# $wait seconds, after the provider has had several feedback messages.
sub slot_passes_change {
    my ($wait) = @_;
    my $lsn = apply_change();
    wait_feedback_cycles(3) or die 'n1 received no feedback from n2';
    return slot_reached($lsn, $wait);
}

# Set synchronous_standby_names on n2 and wait until its walsenders show
# the new rule, so the apply worker's next hold follows it.
sub set_names {
    my ($names, $states) = @_;
    set_guc(2, 'synchronous_standby_names', $names);
    ok(poll_query_until(2, "SELECT string_agg(sync_state, ',' ORDER BY application_name)
                            FROM pg_stat_replication
                            WHERE application_name IN ('s1', 's2')", $states, 30),
       "synchronous_standby_names = '$names' is in effect on n2");
}

# ---------------------------------------------------------------------------
note('a synchronous standby of the subscriber');
# ---------------------------------------------------------------------------
create_standby(2, name => 's1', conf => "hot_standby_feedback = on\n",
               primary_conninfo => 'application_name=s1');
ok(poll_query_until(2, "SELECT count(*) FROM pg_stat_replication WHERE application_name = 's1'",
                    '1', 30),
   's1 streams from n2');
set_guc(2, 'synchronous_commit', 'on', no_reload => 1);
set_names('s1', 'sync');

# ---------------------------------------------------------------------------
note('the feedback carries provider positions');
# ---------------------------------------------------------------------------
# Each commit on n2 waits for s1 to flush, which is the path that once sent
# the subscriber's own commit LSN to the provider.
for my $i (1 .. 20) { apply_change() }
ok(slot_reached(last_applied_lsn(), 60), 'the provider slot advances while the standby is healthy');
is(scalar_query(1, "SELECT bool_and(confirmed_flush_lsn <= pg_current_wal_lsn()
                                    AND confirmed_flush_lsn > '0/0'::pg_lsn)
                    FROM pg_replication_slots WHERE $slot_where"),
   't', "the provider's confirmed_flush_lsn is within its own WAL, not the subscriber's");

# ---------------------------------------------------------------------------
note('the standby frozen: the feedback is held');
# ---------------------------------------------------------------------------
freeze('s1');
my $held_lsn = apply_change();
ok(wait_feedback_cycles(3), 'the provider received feedback while the commit is held');
ok(!slot_reached($held_lsn, 1), 'the provider slot did not pass a change the standby has not flushed');

# The replacement apply worker resumes from the local origin, which already
# includes the held commit, but must not report it to the provider yet.
my $old_apply = apply_worker_pid(2, 'sub_n2_n1', 20);
like($old_apply, qr/^\d+$/, "the apply worker is pid $old_apply");
psql_or_bail(2, "SELECT pg_terminate_backend($old_apply)");
ok(poll_query_until(2, "SELECT count(*) FROM pg_stat_activity
                        WHERE application_name LIKE 'spock apply %' AND pid <> $old_apply",
                    '1', 60),
   'the apply worker restarted');
ok(wait_feedback_cycles(3), 'the provider received feedback from the restarted apply worker');
ok(!slot_reached($held_lsn, 1), 'the provider slot did not pass the held change after the restart');

thaw('s1');
# The apply worker polls for the release while commits are held, so the
# slot must catch up promptly and not only on the next provider keepalive.
ok(slot_reached($held_lsn, 15), 'the provider slot advances after the standby resumes');

# ---------------------------------------------------------------------------
note('a hold released after its commit left the local flush tracking');
# ---------------------------------------------------------------------------
# The apply worker forgets a commit once it is flushed locally.  If the
# standby releases the commit only after that, while a later commit is
# still unflushed locally, the local tracking has no flush position to
# give, and the feedback must still report the released commit.  So: pause
# the standby's walreceiver, so no hold is released, and n2's walwriter, so
# the apply worker's commits stay unflushed; apply A and flush n2's WAL with
# a checkpoint; apply B; resume the walreceiver: A is released, B is not.
set_guc(2, 'autovacuum', 'off');
$walwriter = scalar_query(2, "SELECT pid FROM pg_stat_activity WHERE backend_type = 'walwriter'");
like($walwriter, qr/^\d+$/, "n2's walwriter is pid $walwriter");
freeze('s1');
kill('STOP', $walwriter);

my $a_end = apply_change();
psql_or_bail(2, "CHECKPOINT");
my $flush_before_b = scalar_query(2, "SELECT pg_current_wal_flush_lsn()");
my $b_end = apply_change();
isnt($b_end, $a_end, "A ends at $a_end and B at $b_end on n1");

# B was written after the checkpoint, so it is unflushed while n2's flush
# position has not moved.  Something other than the walwriter may flush
# it; the checks that need B unflushed are then skipped, not failed.
thaw('s1');
my ($reached_a, $passed_b, $b_flushed) = (0, 0, 0);
for (1 .. 300) {
    my $r = scalar_query(1,
        "SELECT bool_and(confirmed_flush_lsn >= '$a_end'::pg_lsn)::int
                || ',' || bool_or(confirmed_flush_lsn >= '$b_end'::pg_lsn)::int
           FROM pg_replication_slots WHERE $slot_where");
    if (scalar_query(2, "SELECT pg_current_wal_flush_lsn()") ne $flush_before_b) {
        $b_flushed = 1;
        last;
    }
    ($reached_a, $passed_b) = split(/,/, $r);
    last if $reached_a eq '1';
    usleep(100_000);
}
SKIP: {
    skip 'B was flushed on n2 by something else; this run cannot tell '
       . 'the released position from the local one', 2 if $b_flushed;
    is($reached_a, '1', 'the provider slot reaches the released commit A while B is unflushed on n2');
    is($passed_b, '0', 'and does not pass B, which n2 has not flushed');
}
kill('CONT', $walwriter);
$walwriter = undef;
ok(slot_reached($b_end, 30), 'the provider slot reaches B once n2 flushes it');
reset_guc(2, 'autovacuum');

# ---------------------------------------------------------------------------
note('how the hold follows the rule in synchronous_standby_names');
# ---------------------------------------------------------------------------
create_standby(2, name => 's2', conf => "hot_standby_feedback = on\n",
               primary_conninfo => 'application_name=s2');
ok(poll_query_until(2, "SELECT count(*) FROM pg_stat_replication
                        WHERE application_name IN ('s1', 's2')", '2', 30),
   'both standbys stream from n2');

set_names('ANY 2 (s1, s2)', 'quorum,quorum');
ok(slot_passes_change(30), 'ANY 2 (s1, s2), both healthy: the slot passes a change both have');

freeze('s1');
set_names('FIRST 1 (s1, s2)', 'sync,potential');
ok(!slot_passes_change(10), 'FIRST 1 (s1, s2), s1 frozen: held, s1 is the standby that counts');
thaw('s1');
ok(slot_reached(last_applied_lsn(), 30), 'the slot catches up when s1 resumes');

freeze('s1');
set_names('ANY 1 (s1, s2)', 'quorum,quorum');
ok(slot_passes_change(30), 'ANY 1 (s1, s2), s1 frozen: the slot passes, s2 is enough');

set_names('ANY 2 (s1, s2)', 'quorum,quorum');
ok(!slot_passes_change(10), 'ANY 2 (s1, s2), s1 frozen: held, two are needed');
thaw('s1');
ok(slot_reached(last_applied_lsn(), 30), 'the slot catches up when s1 resumes');

set_names('ANY 2 (*)', 'quorum,quorum');
stop_standby('s2');
ok(poll_query_until(2, "SELECT count(*) FROM pg_stat_replication WHERE application_name = 's2'",
                    '0', 30),
   's2 is gone from n2');
ok(!slot_passes_change(10), 'ANY 2 (*), s2 stopped: held, one standby is too few');

# ---------------------------------------------------------------------------
note('a subscriber of another node named next to the standby');
# ---------------------------------------------------------------------------
# n1 subscribes to n2 and n2 lists that subscription together with s1.  The
# subscriber is not a failover target, so the hold must still wait for s1
# alone.
set_names('s1', 'sync');
ok(slot_reached(last_applied_lsn(), 30), 'the slot catches up with s1 alone required');
sub_create(1, 'sub_n1_n2', 2, sync_structure => 0, sync_data => 0);
my $sub2_slot = scalar_query(1,
    "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n1_n2'");
set_guc(2, 'synchronous_standby_names', "s1, $sub2_slot");
ok(poll_query_until(2, "SELECT count(*) FROM pg_stat_replication
                        WHERE application_name = '$sub2_slot' AND sync_state <> 'async'", '1', 30),
   "n1's subscription is connected to n2 and named as a standby");

freeze('s1');
ok(!slot_passes_change(10),
   'held while the physical standby is behind, although the subscriber is a listed standby');
thaw('s1');
ok(slot_reached(last_applied_lsn(), 15), 'the slot advances after the physical standby resumes');
psql_or_bail(1, "SELECT spock.sub_drop('sub_n1_n2')");

# ---------------------------------------------------------------------------
note('failover of the subscriber to its standby');
# ---------------------------------------------------------------------------
# Every row n1 committed must be on the promoted standby: the provider's
# slot never passed a change s1 did not have.
set_names('s1', 'sync');
for my $i (1 .. 20) { apply_change() }
ok(slot_reached(last_applied_lsn(), 60), 'the provider slot reached the last change');
my $expected = scalar_query(1, "SELECT count(*) FROM hold_t");
stop_node(2);
promote_standby('s1');
ok(poll_query_until('s1', "SELECT pg_is_in_recovery()", 'f', 30), 's1 is promoted');
is(scalar_query('s1', "SELECT count(*) FROM hold_t"), $expected,
   "the promoted standby has all $expected rows the provider committed");
is(scalar_query('s1', "SELECT bool_and(v IS NOT NULL) FROM hold_t
                       WHERE id IN (1, $expected)"),
   't', 'including the first and the last');

reset_guc(1, 'wal_sender_timeout');
$cluster_up = 0;
destroy_cluster('teardown');
done_testing();
