#!/usr/bin/env perl
#
# 306_apply_transient_error_retry.pl - transient apply errors are retried, not treated as exceptions
#
# tier: pr
#
# Some apply-worker errors are transient: the same transaction succeeds on
# a later attempt.  Contention (40P01 deadlock, 55P03 lock not available)
# clears when the contending local transaction goes away, resource
# exhaustion (class 53) when the shortage passes, and a restarting or
# recovering provider (57P02, 57P03) comes back.  All must take the
# abort-and-rethrow path: the worker exits without advancing the
# replication origin, the manager respawns it after
# spock.restart_delay_default, and the provider re-streams the transaction.
# None may enter the exception path, which is for permanent data faults and
# would disable the subscription (sub_disable) or drop the transaction or
# row (transdiscard, discard).
#
# The first part gates apply on a control row read by a replica trigger,
# standing in for a contending local transaction: while the gate is closed
# every attempt raises the chosen SQLSTATE, and opening it is the local
# transaction going away.  That makes "the error clears and the transaction
# then applies" deterministic.  Codes that must stay permanent follow.  The
# last part provokes a real PostgreSQL-detected deadlock between the apply
# worker and a local session and asserts the worker is the victim, retries,
# and applies the transaction in full.

use strict;
use warnings;
use lib 't';
use Test::More;
use POSIX ();
use SpockTest qw(
    create_cluster destroy_cluster pg_bin node_port get_test_config
    psql_or_bail scalar_query sub_create set_guc
    wait_for_sub_status wait_for_row poll_query_until
    log_offset log_since wait_for_log log_matches
);

# A short restart delay keeps the retries quick; the pacing assertion below
# is written against this value.
my $RESTART_DELAY_MS = 1000;
create_cluster(2, 'provider and subscriber cluster',
               extra_conf => "spock.restart_delay_default = $RESTART_DELAY_MS");

# Gate table and replica trigger live on the subscriber only; n1 has no
# subscription back to n2, so this DDL is not replicated.
psql_or_bail(2, q{
    CREATE TABLE gate (id int PRIMARY KEY, blocked boolean, errcode text);
    INSERT INTO gate VALUES (1, true, '40P01');
    CREATE FUNCTION gate_check() RETURNS trigger LANGUAGE plpgsql AS $$
    DECLARE
        g record;
    BEGIN
        SELECT blocked, errcode INTO g FROM gate WHERE id = 1;
        IF g.blocked THEN
            RAISE EXCEPTION 'injected transient apply failure'
                USING ERRCODE = g.errcode;
        END IF;
        RETURN NEW;
    END $$;
});

# Each retryable SQLSTATE reaches one of two branches in apply_work()'s
# PG_CATCH, which log differently.
my $CONTENTION_LOG = qr/transient error \(deadlock\/lock timeout\), will restart and retry/;
my $RESOURCE_LOG   = qr/transient resource error, will restart and retry/;
my $CONNECTION_LOG = qr/connection error during apply, exiting via rethrow/;

# All tables are created up front so that no DDL is replicated while apply
# is gated.
my @phases = (
    # Contention.  40001 is absent: see the contention branch in
    # spock_apply.c for why it is no longer classified as retryable.
    { table => 'retry_discard',      mode => 'discard',      errcode => '40P01', logpat => $CONTENTION_LOG },
    { table => 'retry_transdiscard', mode => 'transdiscard', errcode => '40P01', logpat => $CONTENTION_LOG },
    { table => 'retry_sub_disable',  mode => 'sub_disable',  errcode => '40P01', logpat => $CONTENTION_LOG },
    { table => 'retry_lock_timeout', mode => 'sub_disable',  errcode => '55P03', logpat => $CONTENTION_LOG },
    # Class 53, insufficient resources.  All four members are covered because
    # the C code tests the whole category; enumerating them here pins that.
    { table => 'retry_disk_full',    mode => 'transdiscard', errcode => '53100', logpat => $RESOURCE_LOG },
    { table => 'retry_out_of_mem',   mode => 'sub_disable',  errcode => '53200', logpat => $RESOURCE_LOG },
    { table => 'retry_too_many_con', mode => 'discard',      errcode => '53300', logpat => $RESOURCE_LOG },
    { table => 'retry_conf_limit',   mode => 'sub_disable',  errcode => '53400', logpat => $RESOURCE_LOG },
    # Provider going away or not ready yet; these take the connection branch.
    { table => 'retry_crash_shut',   mode => 'sub_disable',  errcode => '57P02', logpat => $CONNECTION_LOG },
    { table => 'retry_cannot_conn',  mode => 'transdiscard', errcode => '57P03', logpat => $CONNECTION_LOG },
);

# Codes that must NOT be classified as retryable.  Each is the specific
# hazard that makes a whole-category test wrong for its class, so these are
# what catch a future ERRCODE_TO_CATEGORY() collapse of the class 08 or
# class 40 checks.  Run in discard mode so the subscription survives.
my @permanent = (
    { table => 'permanent_constraint', errcode => '40002',
      why => 'deferred constraint violation (class 40) stays permanent' },
    { table => 'permanent_protocol',   errcode => '08P01',
      why => 'protocol violation (class 08) stays permanent' },
);

for my $phase (@phases, @permanent) {
    my $t = $phase->{table};
    psql_or_bail($_, "CREATE TABLE $t (id int PRIMARY KEY, val text)") for 1, 2;
    psql_or_bail(2, "CREATE TRIGGER ${t}_gate BEFORE INSERT ON $t " .
                    "FOR EACH ROW EXECUTE FUNCTION gate_check(); " .
                    "ALTER TABLE $t ENABLE REPLICA TRIGGER ${t}_gate");
}
psql_or_bail($_, "CREATE TABLE deadlock_real (id int PRIMARY KEY, v int)") for 1, 2;

sub_create(2, 'sub_n1_n2', 1, sync_structure => 0, sync_data => 0);
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 30),
   'subscription starts in replicating state');

# ---------------------------------------------------------------------------
note('injected transient SQLSTATEs are retried');
# ---------------------------------------------------------------------------
for my $phase (@phases) {
    my $t    = $phase->{table};
    my $mode = $phase->{mode};
    my $ec   = $phase->{errcode};
    my $tag  = "$ec/$mode";

    set_guc(2, 'spock.exception_behaviour', $mode);

    # Close the gate: every apply attempt for this table now raises $ec.
    psql_or_bail(2, "UPDATE gate SET blocked = true, errcode = '$ec' WHERE id = 1");

    my $off = log_offset(2);
    psql_or_bail(1, "INSERT INTO $t VALUES (1, 'must survive $tag')");
    ok(wait_for_log(2, qr/injected transient apply failure/, $off, 60),
       "$tag: apply worker hits the transient error");

    # An observation window: the error handler must be given time to do
    # the wrong thing (disable the subscription, log and discard) before
    # the test asserts it did not.  There is nothing to poll for, and the
    # window also measures the retry pacing below.
    sleep(3);

    is(scalar_query(2, "SELECT sub_enabled FROM spock.subscription WHERE sub_name = 'sub_n1_n2'"),
       't', "$tag: subscription is not disabled");
    is(scalar_query(2, "SELECT count(*) FROM spock.exception_log WHERE table_name = '$t'"),
       '0', "$tag: transaction is not logged to exception_log");
    is(scalar_query(2, "SELECT count(*) FROM $t WHERE id = 1"),
       '0', "$tag: row is not applied while the error persists");
    like(log_since(2, $off), $phase->{logpat}, "$tag: error is classified as retryable");

    # Every retry branch must set restart_delay to restart_delay_default; a
    # branch that leaves the restart_delay_on_exception (default 0) installed
    # by handle_begin() respawns the worker as fast as it can reconnect and
    # re-stream.  Over the 3 s window above a worker paced at 1 s makes a
    # handful of attempts; an unpaced branch was measured at ~80 per second.
    my $retries = log_matches(2, $phase->{logpat}, $off);
    cmp_ok($retries, '<=', 6, "$tag: retries are paced, not spinning ($retries in the window)");

    # Open the gate: this is the contending local transaction going away.
    psql_or_bail(2, "UPDATE gate SET blocked = false WHERE id = 1");

    ok(wait_for_row(2, $t, 'id = 1', 90), "$tag: transaction applies on retry");
    ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 60),
       "$tag: subscription returns to replicating state");
    is(scalar_query(2, "SELECT count(*) FROM spock.exception_log WHERE table_name = '$t'"),
       '0', "$tag: retried transaction leaves no exception_log entry");
}

# ---------------------------------------------------------------------------
note('permanent SQLSTATEs reach the exception path');
# ---------------------------------------------------------------------------
set_guc(2, 'spock.exception_behaviour', 'discard');
for my $phase (@permanent) {
    my $t   = $phase->{table};
    my $ec  = $phase->{errcode};
    my $tag = "$ec/permanent";

    psql_or_bail(2, "UPDATE gate SET blocked = true, errcode = '$ec' WHERE id = 1");

    my $off = log_offset(2);
    psql_or_bail(1, "INSERT INTO $t VALUES (1, 'must not be retried')");
    ok(wait_for_log(2, qr/injected transient apply failure/, $off, 60),
       "$tag: apply worker hits the error");
    ok(poll_query_until(2, "SELECT count(*) >= 1 FROM spock.exception_log WHERE table_name = '$t'", 't', 60),
       "$tag: $phase->{why} - reaches the exception path");

    my $new_log = log_since(2, $off);
    unlike($new_log, $CONTENTION_LOG, "$tag: not classified as contention");
    unlike($new_log, $RESOURCE_LOG,   "$tag: not classified as a resource shortage");
    unlike($new_log, $CONNECTION_LOG, "$tag: not classified as a connection error");

    psql_or_bail(2, "UPDATE gate SET blocked = false WHERE id = 1");
}

# ---------------------------------------------------------------------------
note('a real deadlock with a local session is retried');
# ---------------------------------------------------------------------------
# Making the apply worker (not the local session) the victim takes care:
# PostgreSQL cancels whichever backend runs the deadlock check and finds a
# cycle, and a waiter runs that check once, deadlock_timeout after it
# starts waiting.  So the worker must be the LAST of the two to enter its
# lock wait:
#
#   1. the replicated transaction updates id=2 first, so apply takes row 2
#   2. an AFTER UPDATE replica trigger on row 2 holds the apply worker
#      there (row 2 already locked) for a fixed window
#   3. inside that window the local session takes row 1 and then blocks on
#      row 2: no cycle exists yet, so its deadlock check finds nothing
#   4. the trigger returns and the apply worker asks for row 1, completing
#      the cycle as the later waiter; its check fires and elects it victim
#
# sub_disable is the mode where mishandling a deadlock is most destructive:
# unfixed, the transient error stops replication altogether.
set_guc(2, 'spock.exception_behaviour', 'sub_disable');
set_guc(2, 'deadlock_timeout', '1s');

# AFTER (not BEFORE) so the apply worker already holds row 2's lock while
# it sleeps.  Replica-only so the local session's own updates never fire
# it.  The sleep is the hold window of step 2 above.
psql_or_bail(2, q{
    CREATE FUNCTION deadlock_hold() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
        PERFORM pg_sleep(5);
        RETURN NULL;
    END $$;
    CREATE TRIGGER deadlock_hold_trg AFTER UPDATE ON deadlock_real
        FOR EACH ROW WHEN (NEW.id = 2) EXECUTE FUNCTION deadlock_hold();
    ALTER TABLE deadlock_real ENABLE REPLICA TRIGGER deadlock_hold_trg;
});

psql_or_bail(1, "INSERT INTO deadlock_real VALUES (1, 1), (2, 2)");
ok(wait_for_row(2, 'deadlock_real', 'id = 2', 60), 'seed rows replicate to the subscriber');

my $off = log_offset(2);

# Row 2 is updated first so that apply holds it while the trigger sleeps.
psql_or_bail(1, q{
    BEGIN;
    UPDATE deadlock_real SET v = 200 WHERE id = 2;
    UPDATE deadlock_real SET v = 100 WHERE id = 1;
    COMMIT;
});

# Block until the apply worker is inside deadlock_hold(): pg_sleep()
# reports wait_event PgSleep.  A fixed delay would race: if apply had not
# yet taken row 2, the local transaction would take and release it
# unopposed and no cycle would form.
ok(poll_query_until(2, "SELECT count(*) >= 1 FROM pg_stat_activity " .
                       "WHERE application_name LIKE 'spock apply %' AND wait_event = 'PgSleep'", 't', 60),
   'apply worker is inside the hold trigger, holding row 2');

# The contending local transaction: takes row 1, then blocks on row 2.  It
# unblocks the moment the apply worker is aborted, then rolls back, which
# is what lets the retry finally succeed.  It is run from a forked child
# because it blocks until the deadlock is resolved.
my $config = get_test_config();
my $local_sql = 'BEGIN; ' .
                'UPDATE deadlock_real SET v = -1 WHERE id = 1; ' .
                'UPDATE deadlock_real SET v = -2 WHERE id = 2; ' .
                'ROLLBACK;';
my $local_pid = fork();
die 'fork() failed' unless defined $local_pid;
if ($local_pid == 0) {
    # Never exit() from this child: it is a fork of a Test::More process
    # and carries the parent's Test::Builder state and SpockTest's END
    # handler; a normal exit would finalise the TAP plan a second time and
    # run destroy_cluster() under the parent.  POSIX::_exit() skips both.
    open(STDOUT, '>>', $config->{log_file}) or POSIX::_exit(127);
    open(STDERR, '>>', $config->{log_file}) or POSIX::_exit(127);
    exec(pg_bin() . '/psql', '-X', '-h', $config->{host}, '-p', node_port(2),
         '-U', $config->{db_user}, '-d', $config->{db_name}, '-c', $local_sql);
    POSIX::_exit(127);
}

ok(wait_for_log(2, qr/deadlock detected/, $off, 90), 'PostgreSQL detects a deadlock on the subscriber');

# This message is only reachable when the apply worker itself was the
# victim, so it also rules out the local session having been chosen.
ok(wait_for_log(2, qr/transient error \(deadlock\/lock timeout\), will restart and retry.*40P01/, $off, 30),
   'apply worker is the deadlock victim and classifies it as transient');

waitpid($local_pid, 0);

is(scalar_query(2, "SELECT sub_enabled FROM spock.subscription WHERE sub_name = 'sub_n1_n2'"), 't',
   'subscription is not disabled by the deadlock');
is(scalar_query(2, "SELECT count(*) FROM spock.exception_log WHERE table_name = 'deadlock_real'"), '0',
   'deadlocked transaction is not logged to exception_log');

# The local transaction rolled back, so the retry has a clear field: both
# updates of the replicated transaction must land.
ok(poll_query_until(2, "SELECT string_agg(v::text, ',' ORDER BY id) = '100,200' FROM deadlock_real", 't', 120),
   'deadlocked transaction applies in full on retry');
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 60), 'subscription returns to replicating state');
unlike(log_since(2, $off), qr/Transaction failed, subscription will be disabled/,
       'deadlock does not enter the sub_disable exception path');

destroy_cluster('teardown');
done_testing();
