#!/usr/bin/env perl
#
# 609_slot_failover_receive_behind.pl - a slot copy waits for WAL the standby lacks
#
# tier: daily
#
# A new failover slot copy starts at the primary slot's restart_lsn.  While
# the standby has not received that WAL yet, the only position it could
# start at instead is the end of the WAL received.  A standby that is
# catching up receives WAL in chunks that end on page boundaries, so that
# position is usually inside a record, and decoding cannot start there:
# the worker ended with "could not find record while advancing replication
# slot" on every pass until the standby caught up, synchronizing nothing
# meanwhile.  Where the standby cannot decode, the copy was made persistent
# at a position no subscriber could start from.  The worker now creates
# the copy only once the standby has received the primary slot's
# restart_lsn.
#
# A copy that already exists had a related problem where the standby
# cannot decode: its restart_lsn was moved to the oldest restart_lsn of the
# primary's slots even when the standby had not received that WAL, so a
# promotion left the slot pointing at WAL the node never had.  The worker
# now leaves the copy's restart_lsn alone until that WAL is received.
#
# n2 subscribes to n1, which has a physical standby.  The standby's
# walreceiver is stopped (SIGSTOP) while n1 writes many 1 MB records and
# moves its slot past them, then let run just long enough to receive part
# of them.  The existing copy is synchronized with a restart_lsn within the
# WAL received; once dropped, no new copy is made until the standby has
# the restart_lsn; when the walreceiver is let go the copy appears, becomes
# persistent, and the worker never failed to read a record.  This runs
# twice on the same standby: with positions copied as they are, then, on
# PostgreSQL 16 and later, with the worker decoding the copy's WAL.
#
# The worker exists on PostgreSQL 17 and older only.

use strict;
use warnings;
use lib 't';
use Test::More;
use Time::HiRes qw(usleep);
use SpockTest qw(create_cluster destroy_cluster create_standby pg_major psql
                 psql_or_bail scalar_query sub_create set_guc reset_guc
                 poll_query_until wait_for_row log_offset log_since
                 standby_walreceiver_pid get_test_config);

plan skip_all => 'the spock_failover_slots worker is not used on PostgreSQL 18 and later'
    if pg_major() >= 18;

my $db = get_test_config()->{db_name};

# 1 MB records, so nearly every page boundary is inside one.  The run has to
# be much longer than what the walreceiver takes in during one burst, which
# is around 5 MB.
my $PAD_RECORDS = 64;

my $walreceiver_pid;

# Never leave a stopped walreceiver behind.
END { kill('CONT', $walreceiver_pid) if $walreceiver_pid }

sub wait_with_step {
    my ($timeout, $poll, $step, $cond) = @_;
    for (1 .. int($timeout / $poll)) {
        $step->();
        return 1 if $cond->();
        usleep($poll * 1_000_000);
    }
    return 0;
}

create_cluster(2, 'two nodes');
psql_or_bail(1, "CREATE TABLE behind_t (id serial PRIMARY KEY, v text)");
sub_create(2, 'sub_n2_n1', 1);
my $slot = scalar_query(2,
    "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n2_n1'");
ok(poll_query_until(1, "SELECT active FROM pg_replication_slots WHERE slot_name = '$slot'",
                    't', 30),
   "slot '$slot' is active on n1");
psql_or_bail(1, "INSERT INTO behind_t (v) VALUES ('before standby')");
ok(wait_for_row(2, 'behind_t', "v = 'before standby'", 30), 'n2 replicates from n1');

# The walsender must not give up on the walreceiver while it is stopped.
set_guc(1, 'wal_sender_timeout', '0');

# ---------------------------------------------------------------------------
note('a standby with the worker passing every second');
# ---------------------------------------------------------------------------
# It copies positions as they are until spock.failover_slots_database is
# set for the second round.
my $conf = "hot_standby_feedback = on\n"
         . "wal_sender_timeout = 60s\n"
         . "spock.failover_slots_naptime = 1s\n"
         . "spock.failover_slots_feedback_naptime = 1s\n";
$conf .= "sync_replication_slots = off\n" if pg_major() >= 17;
create_standby(1, name => 'sb1', conf => $conf, primary_conninfo => "dbname=$db");
ok(poll_query_until('sb1', "SELECT temporary FROM pg_replication_slots WHERE slot_name = '$slot'",
                    'f', 60),
   "the worker made a persistent copy of '$slot' on the standby");

# The worker synchronizes nothing while the primary's oldest slot is past
# the last WAL position the walreceiver has heard of.  n1's slot can move
# once more after the walreceiver was stopped, when n2 confirms the last
# checkpoint.  If it has, let the walreceiver run for another burst so it
# hears of the newer position.
sub hear_primary_slot {
    my $restart = scalar_query(1, "SELECT restart_lsn FROM pg_replication_slots
                                    WHERE slot_name = '$slot'");
    return unless $walreceiver_pid && length($restart);
    return unless scalar_query('sb1', "SELECT latest_end_lsn < '$restart'
                                       FROM pg_stat_wal_receiver") eq 't';
    kill('CONT', $walreceiver_pid);
    usleep(5_000);
    kill('STOP', $walreceiver_pid);
}

# One round: while it is behind, the walreceiver is sent WAL in chunks that
# end on page boundaries, so stopping it in the middle of a long run of
# 1 MB records leaves its flush position on a page boundary inside a
# record.  How far it gets before it is stopped again depends on timing, so
# that step is repeated if it received everything.
sub run_round {
    my ($mode) = @_;
    note("round: positions $mode");

    my ($slot_restart, $pad_start, $behind) = ('', '', 0);

    ATTEMPT: foreach my $attempt (1 .. 3) {
        $walreceiver_pid = standby_walreceiver_pid('sb1', 30);
        BAIL_OUT('no walreceiver on the standby') unless $walreceiver_pid =~ /^\d+$/;
        kill('STOP', $walreceiver_pid);

        $pad_start = scalar_query(1, "SELECT pg_current_wal_lsn()");
        psql_or_bail(1, "SELECT count(*) FROM (
                             SELECT pg_logical_emit_message(false, 'pad', repeat('x', 1000000))
                               FROM generate_series(1, $PAD_RECORDS)) s");
        my $pad_end = scalar_query(1, "SELECT pg_current_wal_lsn()");

        # n1's slot moves to a running-xacts record once n2 has confirmed it.
        my $moved = wait_with_step(60, 1, sub {
            psql_or_bail(1, "INSERT INTO behind_t (v) VALUES ('move slot'); CHECKPOINT");
        }, sub {
            $slot_restart = scalar_query(1, "SELECT restart_lsn FROM pg_replication_slots
                                              WHERE slot_name = '$slot' AND restart_lsn > '$pad_end'");
            return length($slot_restart) > 0;
        });
        BAIL_OUT("n1's slot did not move past the padding") unless $moved;

        # Let the walreceiver run in short bursts until it has flushed part
        # of the padding, so that its flush position is inside a record.  By
        # then it has also heard of WAL past the primary slot's restart_lsn,
        # which is when the worker starts synchronizing again.
        foreach my $burst (1 .. 200) {
            kill('CONT', $walreceiver_pid);
            usleep(5_000);
            kill('STOP', $walreceiver_pid);

            my $state = scalar_query('sb1',
                "SELECT (flushed_lsn < '$slot_restart')::int || ',' ||
                        (latest_end_lsn >= '$slot_restart' AND flushed_lsn > '$pad_start')::int || ',' ||
                        flushed_lsn
                   FROM pg_stat_wal_receiver");
            my ($short, $inside, $flushed) = split /,/, $state;
            next unless defined $inside;
            if (!$short) {
                note("attempt $attempt: the walreceiver received everything, trying again");
                kill('CONT', $walreceiver_pid);
                next ATTEMPT;
            }
            if ($inside) {
                note("standby received up to $flushed, padding starts at $pad_start, "
                   . "primary slot restart_lsn is $slot_restart");
                $behind = 1;
                last ATTEMPT;
            }
        }
        kill('CONT', $walreceiver_pid);
    }
    ok($behind, "[$mode] the standby received only part of the WAL up to the primary slot's restart_lsn");

    # The existing copy.  Its confirmed position moving into the padding
    # shows that the worker has synchronized it in this state.
    ok(wait_with_step(30, 0.5, \&hear_primary_slot, sub {
           scalar_query('sb1', "SELECT count(*) FROM pg_replication_slots
                                WHERE slot_name = '$slot' AND confirmed_flush_lsn > '$pad_start'") eq '1';
       }),
       "[$mode] the worker synchronized the existing copy");
    is(scalar_query('sb1', "SELECT s.restart_lsn <= r.flushed_lsn
                            FROM pg_replication_slots s, pg_stat_wal_receiver r
                            WHERE s.slot_name = '$slot'"), 't',
       "[$mode] the existing copy's restart_lsn is within the WAL received");
    # The end of the WAL received is inside a record here, so the copy must
    # not have been moved to it.
    is(scalar_query('sb1', "SELECT s.restart_lsn <> r.flushed_lsn
                            FROM pg_replication_slots s, pg_stat_wal_receiver r
                            WHERE s.slot_name = '$slot'"), 't',
       "[$mode] the existing copy's restart_lsn is not the end of the WAL received");

    # A new copy.  The worker must wait for the WAL rather than start a copy
    # at the end of what was received.
    my $log_from = log_offset('sb1');
    my $not_yet_re = qr/not creating replication slot "\Q$slot\E" yet/;
    wait_with_step(30, 0.2, sub { psql('sb1', "SELECT pg_drop_replication_slot('$slot')") }, sub {
        log_since('sb1', $log_from) =~ $not_yet_re
            || scalar_query('sb1', "SELECT count(*) FROM pg_replication_slots
                                    WHERE slot_name = '$slot'") eq '0';
    }) or BAIL_OUT('could not drop the copy on the standby');

    ok(wait_with_step(30, 1, \&hear_primary_slot, sub { log_since('sb1', $log_from) =~ $not_yet_re }),
       "[$mode] the worker waits for the standby to receive the restart_lsn");
    is(scalar_query('sb1', "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$slot'"),
       '0', "[$mode] no copy exists while the restart_lsn has not been received");
    my $restart_now = scalar_query(1, "SELECT restart_lsn FROM pg_replication_slots
                                        WHERE slot_name = '$slot'");
    is(scalar_query('sb1', "SELECT flushed_lsn < '$restart_now' FROM pg_stat_wal_receiver"), 't',
       "[$mode] and the standby is still short of it");

    # Let the standby catch up.  The copy is created and becomes persistent.
    kill('CONT', $walreceiver_pid);
    $walreceiver_pid = undef;
    ok(poll_query_until('sb1', "SELECT temporary FROM pg_replication_slots WHERE slot_name = '$slot'",
                        'f', 60),
       "[$mode] the copy is persistent once the standby has caught up");

    # ok() rather than unlike(): a failed unlike() prints the whole log.
    my $log = log_since('sb1', $log_from);
    ok($log !~ /could not find record while advancing replication slot/,
       "[$mode] the worker never failed to read a record");
    ok($log !~ /TRAP:|was terminated by signal/, "[$mode] no process on the standby crashed");
}

run_round('copied');

SKIP: {
    skip 'PostgreSQL 15 cannot decode WAL on a standby', 9 if pg_major() < 16;
    set_guc('sb1', 'spock.failover_slots_database', $db, restart => 1);
    poll_query_until('sb1', "SELECT count(*) FROM pg_stat_wal_receiver WHERE status = 'streaming'",
                     '1', 30)
        or BAIL_OUT('the standby did not resume streaming after the restart');
    run_round('decoded');
}

reset_guc(1, 'wal_sender_timeout');
destroy_cluster('teardown');
done_testing();
