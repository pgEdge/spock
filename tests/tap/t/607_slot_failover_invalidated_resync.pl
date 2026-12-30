#!/usr/bin/env perl
#
# 607_slot_failover_invalidated_resync.pl - an invalidated slot copy is recreated
#
# tier: daily
#
# The spock_failover_slots worker must not keep a synced slot that was
# invalidated on the standby.  It used to acquire such a slot and advance
# its LSN and catalog_xmin each pass, so the slot looked current but could
# not be used after a promotion.  Now the worker drops it and creates it
# again from the primary, unless spock.failover_slots_recreate_invalidated
# is off, in which case it leaves the copy alone and says so once.
#
# n2 subscribes to n1, which has a physical standby that copies the slot.
# Sync is paused (hot_standby_feedback off), max_slot_wal_keep_size set
# and WAL generated so a restartpoint invalidates the copy.  Sync resumes
# with recreation off, then on with the subscriber stopped: the copy is
# recreated as a temporary slot that waits for n1's slot while a second
# slot keeps being synchronized; turning sync off drops the pending copy
# and turning it on makes a new one.  The subscriber comes back and the
# copy becomes persistent.  Last, a slot on n1 that never moves gets a
# copy that stays pending, and a promotion must drop it, not persist it.
#
# The worker exists on PostgreSQL 17 and older only.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster create_standby promote_standby
                 pg_major pg_bin psql psql_or_bail scalar_query sub_create
                 set_guc reset_guc poll_query_until wait_for_standby_catchup
                 log_matches get_test_config);

plan skip_all => 'the spock_failover_slots worker is not used on PostgreSQL 18 and later'
    if pg_major() >= 18;

# The second slot uses test_decoding.
my $pkglibdir = `"@{[pg_bin()]}/pg_config" --pkglibdir`;
chomp $pkglibdir;
plan skip_all => "test_decoding is not installed in $pkglibdir"
    unless grep { -e "$pkglibdir/test_decoding.$_" } qw(so dylib dll);

my $db = get_test_config()->{db_name};

# Poll $cond, running $step before each try, until it is true or $timeout
# seconds have passed.  For checks the worker only makes progress on when
# the primary writes something.
sub wait_with_step {
    my ($timeout, $step, $cond) = @_;
    for (1 .. $timeout) {
        $step->();
        return 1 if $cond->();
        sleep(1);
    }
    return 0;
}

create_cluster(2, 'two nodes');
sub_create(2, 'sub_n2_n1', 1);
my $slot = scalar_query(2,
    "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n2_n1'");
ok(poll_query_until(1, "SELECT active FROM pg_replication_slots WHERE slot_name = '$slot'",
                    't', 30),
   "slot '$slot' is active on n1");
psql_or_bail(1, "CREATE TABLE inval_t (id serial PRIMARY KEY, pad text)");

# A second slot that the test moves by hand, to show the worker keeps
# synchronizing it while it recreates the first one.
my $canary = 'inval_canary';
psql_or_bail(1, "SELECT pg_create_logical_replication_slot('$canary', 'test_decoding')");

# Advance the canary to the current WAL position and return its new
# confirmed_flush_lsn on n1.  The checkpoint logs a running-xacts record so
# restart_lsn can move as well.
sub advance_canary {
    psql_or_bail(1, "CHECKPOINT;
                     SELECT pg_replication_slot_advance('$canary', pg_current_wal_lsn())");
    return scalar_query(1, "SELECT confirmed_flush_lsn FROM pg_replication_slots
                             WHERE slot_name = '$canary'");
}

sub insert_row { psql_or_bail(1, "INSERT INTO inval_t (pad) VALUES ('x')") }

sub standby_slots {
    return scalar_query('sb1',
        "SELECT string_agg(slot_name || ' tmp=' || temporary || ' '
                           || coalesce(wal_status, '') || ' restart='
                           || coalesce(restart_lsn::text, ''), '; ')
           FROM pg_replication_slots");
}

# Move the slot past a segment boundary so the standby's copy does not stay
# pending long waiting for n1's slot to pass it.
psql_or_bail(1, "SELECT pg_switch_wal()");
insert_row();
my $insert_lsn = scalar_query(1, "SELECT pg_current_wal_lsn()");
ok(poll_query_until(1, "SELECT confirmed_flush_lsn >= '$insert_lsn'::pg_lsn
                        FROM pg_replication_slots WHERE slot_name = '$slot'", 't', 60),
   "slot '$slot' confirmed past the segment switch");

# ---------------------------------------------------------------------------
note('a standby that copies both slots');
# ---------------------------------------------------------------------------
# Copies are decoded on the standby (spock.failover_slots_database) so they
# have a consistent snapshot.
my $conf = "hot_standby_feedback = on\nspock.failover_slots_database = '$db'\n";
$conf .= "sync_replication_slots = off\n" if pg_major() >= 17;
create_standby(1, name => 'sb1', conf => $conf, primary_conninfo => "dbname=$db");
is(scalar_query('sb1', "SELECT pg_is_in_recovery()"), 't', 'the standby is in recovery');

ok(wait_with_step(120, sub { insert_row(); advance_canary() }, sub {
       scalar_query('sb1', "SELECT count(*) FROM pg_replication_slots
                            WHERE slot_name IN ('$slot', '$canary') AND NOT temporary
                              AND wal_status <> 'lost' AND confirmed_flush_lsn IS NOT NULL") eq '2';
   }),
   "copies of '$slot' and '$canary' are on the standby");

# ---------------------------------------------------------------------------
note('the copies are invalidated');
# ---------------------------------------------------------------------------
# hot_standby_feedback off makes the worker skip sync, so the copy keeps
# its old restart_lsn while n1's slot moves ahead.
set_guc('sb1', 'hot_standby_feedback', 'off', no_reload => 1);
set_guc('sb1', 'max_slot_wal_keep_size', '1MB');
ok(poll_query_until('sb1', "SELECT current_setting('hot_standby_feedback') = 'off'
                            AND current_setting('max_slot_wal_keep_size') = '1MB'", 't', 30),
   'the standby picked up the invalidation settings');

for my $i (1 .. 5) {
    psql_or_bail(1, "INSERT INTO inval_t (pad) SELECT repeat('x', 100) FROM generate_series(1, 1000);
                     SELECT pg_switch_wal()");
}
psql_or_bail(1, "CHECKPOINT");
ok(wait_for_standby_catchup('sb1', 60), 'the standby replayed the generated WAL');

# A restartpoint on the standby removes the old WAL and invalidates both
# copies: sync was paused for the canary as well.
my $lost = wait_with_step(30, sub { psql('sb1', "CHECKPOINT") }, sub {
    scalar_query('sb1', "SELECT count(*) FROM pg_replication_slots
                         WHERE slot_name IN ('$slot', '$canary') AND wal_status = 'lost'") eq '2';
});
ok($lost, "the copies of '$slot' and '$canary' are invalidated");
diag(standby_slots()) unless $lost;

# ---------------------------------------------------------------------------
note('sync resumes with recreation off');
# ---------------------------------------------------------------------------
my $left_alone_re = qr/replication slot "\Q$slot\E" is invalidated on the standby, not recreating it/;
reset_guc('sb1', 'max_slot_wal_keep_size', no_reload => 1);
set_guc('sb1', 'spock.failover_slots_recreate_invalidated', 'off', no_reload => 1);
set_guc('sb1', 'hot_standby_feedback', 'on');
ok(wait_with_step(60, \&insert_row, sub { log_matches('sb1', $left_alone_re, 0) > 0 }),
   'the worker reports that it leaves the invalidated copy alone');

# A few more passes: still invalidated, and the report was not repeated.
# The worker's pass is one second; five seconds give it several.
for my $i (1 .. 5) { insert_row(); sleep(1) }
is(scalar_query('sb1', "SELECT wal_status FROM pg_replication_slots WHERE slot_name = '$slot'"),
   'lost', "the copy of '$slot' stays invalidated while recreation is off");
is(log_matches('sb1', $left_alone_re, 0), 1, 'the copy left alone was reported once');

# ---------------------------------------------------------------------------
note('recreation on with the subscriber stopped');
# ---------------------------------------------------------------------------
# With the subscriber stopped n1's slot does not move, so it stays behind
# the position the recreated copy reserves on the standby.  The worker
# must keep the copy pending and go on synchronizing the canary.
psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1')");
ok(poll_query_until(1, "SELECT active FROM pg_replication_slots WHERE slot_name = '$slot'",
                    'f', 60),
   "slot '$slot' is inactive on n1 with the subscription disabled");
reset_guc('sb1', 'spock.failover_slots_recreate_invalidated');

my $pending = wait_with_step(60, \&insert_row, sub {
    scalar_query('sb1', "SELECT temporary FROM pg_replication_slots WHERE slot_name = '$slot'") eq 't';
});
ok($pending, "the recreated copy of '$slot' waits as a temporary slot");
diag(standby_slots()) unless $pending;

# The canary's copy is recreated too.  Its own slot on n1 moves, so it must
# become persistent and keep following even though the first copy is
# stalled below it.  The copy reserved its restart_lsn at the standby's
# position and one advance moves n1's restart_lsn only to the running-xacts
# record before the last one, so keep advancing until n1's slot has passed
# the copy; two rounds show sync keeps running across passes.
for my $round (1 .. 2) {
    my $target = advance_canary();
    my $followed = wait_with_step(90, \&advance_canary, sub {
        scalar_query('sb1', "SELECT NOT temporary AND wal_status <> 'lost'
                                    AND confirmed_flush_lsn >= '$target'::pg_lsn
                               FROM pg_replication_slots WHERE slot_name = '$canary'") eq 't';
    });
    ok($followed, "the canary is synchronized while '$slot' is pending, round $round");
    diag(standby_slots()) unless $followed;
}
is(scalar_query('sb1', "SELECT temporary FROM pg_replication_slots WHERE slot_name = '$slot'"),
   't', "the copy of '$slot' is still pending while the subscriber is stopped");

# When sync stops the worker must drop the pending copy, since it is not
# caught up and could not serve a subscriber after a promotion.  The
# persistent canary must stay.
set_guc('sb1', 'hot_standby_feedback', 'off');
ok(poll_query_until('sb1', "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$slot'",
                    '0', 60),
   "the pending copy of '$slot' is dropped while sync is off");
is(scalar_query('sb1', "SELECT count(*) FROM pg_replication_slots
                        WHERE slot_name = '$canary' AND NOT temporary"),
   '1', 'the persistent canary is kept while sync is off');

set_guc('sb1', 'hot_standby_feedback', 'on');
ok(wait_with_step(60, \&insert_row, sub {
       scalar_query('sb1', "SELECT temporary FROM pg_replication_slots WHERE slot_name = '$slot'") eq 't';
   }),
   "the copy of '$slot' is pending again once sync resumes");

# ---------------------------------------------------------------------------
note('the subscriber comes back');
# ---------------------------------------------------------------------------
psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1')");
my $valid = wait_with_step(180, sub { insert_row(); psql_or_bail(1, "CHECKPOINT") }, sub {
    scalar_query('sb1', "SELECT count(*) FROM pg_replication_slots
                         WHERE slot_name = '$slot' AND NOT temporary
                           AND wal_status <> 'lost' AND restart_lsn IS NOT NULL") eq '1';
});
ok($valid, "the worker recreated '$slot' on the standby after the invalidation");
diag(standby_slots()) unless $valid;
ok(log_matches('sb1', qr/replication slot "\Q$slot\E" is invalidated on the standby, recreating it/, 0) > 0,
   'the worker warned about the invalidated copy');
# Once for the first copy, once for the recreated one.
is(log_matches('sb1', qr/created replication slot "\Q$slot\E" on the standby/, 0), 2,
   'the worker reported the copy made persistent, twice over the test');

# ---------------------------------------------------------------------------
note('a promotion with a copy still pending');
# ---------------------------------------------------------------------------
# A copy starts at the primary slot's restart_lsn when the standby still
# keeps that WAL, and is then persistent at once.  It has to wait only when
# the primary's slot is older than the standby's redo pointer.  So create a
# slot on n1 that never moves while sync is off, move the standby's redo
# pointer past it with a restartpoint, and turn sync on again: the copy
# then starts at the redo pointer and stays pending.  A promotion must
# drop it, not persist a copy whose restart_lsn is past what the primary's
# slot still needed.
my $stalled = 'inval_stalled';

sub make_stalled_copy_pending {
    set_guc('sb1', 'hot_standby_feedback', 'off');
    psql_or_bail(1, "SELECT pg_create_logical_replication_slot('$stalled', 'test_decoding')");
    my $stalled_lsn = scalar_query(1,
        "SELECT restart_lsn FROM pg_replication_slots WHERE slot_name = '$stalled'");
    my $redo_passed = wait_with_step(60,
        sub { insert_row(); psql_or_bail(1, "CHECKPOINT"); psql('sb1', "CHECKPOINT") },
        sub { scalar_query('sb1', "SELECT redo_lsn > '$stalled_lsn'::pg_lsn
                                   FROM pg_control_checkpoint()") eq 't' });
    diag("the standby's redo pointer did not pass $stalled_lsn") unless $redo_passed;
    set_guc('sb1', 'hot_standby_feedback', 'on');
    return $redo_passed && poll_query_until('sb1',
        "SELECT temporary FROM pg_replication_slots WHERE slot_name = '$stalled'", 't', 90);
}

ok(make_stalled_copy_pending(), "the copy of '$stalled' is pending on the standby");

# With spock.drop_extra_slots off a persistent copy of a slot the primary no
# longer has is kept, but a pending copy is not a usable slot and goes
# either way.
set_guc('sb1', 'spock.drop_extra_slots', 'off');
psql_or_bail(1, "SELECT pg_drop_replication_slot('$stalled')");
ok(wait_with_step(60, \&insert_row, sub {
       scalar_query('sb1', "SELECT count(*) FROM pg_replication_slots
                            WHERE slot_name = '$stalled'") eq '0';
   }),
   "the pending copy of '$stalled' is dropped once n1 drops the slot, with drop_extra_slots off");
is(scalar_query('sb1', "SELECT count(*) FROM pg_replication_slots
                        WHERE slot_name = '$canary' AND NOT temporary"),
   '1', 'the persistent canary copy is kept');
reset_guc('sb1', 'spock.drop_extra_slots');

ok(make_stalled_copy_pending(), "the copy of '$stalled' is pending on the standby again");

promote_standby('sb1');
ok(poll_query_until('sb1', "SELECT pg_is_in_recovery()", 'f', 30), 'the standby is promoted');
ok(poll_query_until('sb1', "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$stalled'",
                    '0', 60),
   "the pending copy of '$stalled' is dropped after the promotion");
is(log_matches('sb1', qr/created replication slot "\Q$stalled\E" on the standby/, 0), 0,
   "the copy of '$stalled' was never made persistent");

psql_or_bail(1, "SELECT pg_drop_replication_slot('$canary');
                 SELECT pg_drop_replication_slot('$stalled')");
destroy_cluster('teardown');
done_testing();
