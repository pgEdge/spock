#!/usr/bin/env perl
#
# 608_slot_failover_consistent_snapshot.pl - a slot copy keeps a consistent snapshot
#
# tier: daily
#
# After a promotion, decoding starts at the copied slot's restart_lsn.  The
# primary saved a snapshot there, but physical replication does not carry
# it, so the new primary had to build one from scratch: a transaction that
# committed before that snapshot was consistent was never sent, and the
# subscriber silently missed the last commits of the old primary.
#
# The spock_failover_slots worker now decodes the copy's WAL on the standby
# (spock.failover_slots_database), so the copy only ever points at a
# position where the standby has saved a snapshot of its own.
#
# n2 subscribes to n1, whose physical standby first copies positions only
# (no database set) and warns once that the copy has no snapshot.  A
# transaction T1 stays open on n1 so n1's slot keeps a restart_lsn from
# before it.  The database setting is turned on, first to one that does
# not exist (the worker goes on without it and connects once it exists),
# then to the right one: decoding from that restart_lsn cannot be
# consistent while T1 is open and the worker says so, and the copy moves
# on once T1 ends.  With T2 open the same way and the subscription
# disabled, rows are committed on n1, n1 is killed, the standby promoted
# and n2 pointed at it: every row committed on n1 must reach n2.
#
# PostgreSQL 15 cannot decode WAL on a standby, and 18 uses native slot
# synchronization.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster create_standby promote_standby
                 stop_standby start_standby stop_node pg_major pg_bin psql
                 psql_or_bail scalar_query sub_create sub_wait set_guc
                 poll_query_until wait_for_standby_catchup wait_for_row
                 log_matches wait_for_log psql_background node_conninfo
                 get_test_config);

plan skip_all => 'the spock_failover_slots worker cannot decode on a PostgreSQL 15 standby'
    if pg_major() < 16;
plan skip_all => 'the spock_failover_slots worker is not used on PostgreSQL 18 and later'
    if pg_major() >= 18;

# A second slot, which must keep being synchronized while the first cannot
# be made consistent, uses test_decoding.
my $pkglibdir = `"@{[pg_bin()]}/pg_config" --pkglibdir`;
chomp $pkglibdir;
my $have_test_decoding = grep { -e "$pkglibdir/test_decoding.$_" } qw(so dylib dll);

my $db = get_test_config()->{db_name};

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
psql_or_bail(1, "CREATE TABLE snap_t (id int PRIMARY KEY, pad text)");
ok(poll_query_until(2, "SELECT count(*) FROM pg_tables WHERE tablename = 'snap_t'", '1', 60),
   'the table reached n2');

my $canary = 'snap_canary';
psql_or_bail(1, "SELECT pg_create_logical_replication_slot('$canary', 'test_decoding')")
    if $have_test_decoding;

my $next_id = 1;
sub insert_rows {
    my ($n) = @_;
    my ($first, $last) = ($next_id, $next_id + $n - 1);
    psql_or_bail(1, "INSERT INTO snap_t SELECT g, 'x' FROM generate_series($first, $last) g");
    $next_id = $last + 1;
}

sub advance_canary {
    psql_or_bail(1, "CHECKPOINT;
                     SELECT pg_replication_slot_advance('$canary', pg_current_wal_lsn())");
    return scalar_query(1, "SELECT confirmed_flush_lsn FROM pg_replication_slots
                             WHERE slot_name = '$canary'");
}

# Keep advancing the canary until the standby's copy is persistent and has
# followed the first of those advances.
sub canary_followed {
    my ($timeout) = @_;
    my $target = advance_canary();
    return wait_with_step($timeout, \&advance_canary, sub {
        scalar_query('sb1', "SELECT NOT temporary AND confirmed_flush_lsn >= '$target'::pg_lsn
                               FROM pg_replication_slots WHERE slot_name = '$canary'") eq 't';
    });
}

my $no_snapshot_re =
    qr/replication slot "\Q$slot\E" is synchronized without a consistent snapshot/;

# ---------------------------------------------------------------------------
note('a copy made by copying positions');
# ---------------------------------------------------------------------------
my $conf = "hot_standby_feedback = on\n";
$conf .= "sync_replication_slots = off\n" if pg_major() >= 17;
create_standby(1, name => 'sb1', conf => $conf, primary_conninfo => "dbname=$db");

ok(wait_with_step(120, sub { insert_rows(1); psql_or_bail(1, "CHECKPOINT") }, sub {
       scalar_query('sb1', "SELECT count(*) FROM pg_replication_slots
                            WHERE slot_name = '$slot' AND NOT temporary
                              AND confirmed_flush_lsn IS NOT NULL") eq '1';
   }),
   "the copy of '$slot' is on the standby");
SKIP: {
    skip 'test_decoding is not installed', 4 unless $have_test_decoding;
    ok(canary_followed(120), "the copy of '$canary' is on the standby");

    # The once-only report is forgotten when the primary no longer has the
    # slot, so a slot that comes back under the same name is reported again.
    psql_or_bail(1, "SELECT pg_drop_replication_slot('$canary')");
    ok(wait_with_step(60, sub { insert_rows(1) }, sub {
           scalar_query('sb1', "SELECT count(*) FROM pg_replication_slots
                                WHERE slot_name = '$canary'") eq '0';
       }),
       "the copy of '$canary' is dropped with the slot");
    psql_or_bail(1, "SELECT pg_create_logical_replication_slot('$canary', 'test_decoding')");
    ok(canary_followed(120), "the copy of '$canary' is on the standby again");
    is(log_matches('sb1', qr/replication slot "\Q$canary\E" is synchronized without a consistent snapshot/, 0),
       2, 'the recreated slot is reported again');
}
is(log_matches('sb1', $no_snapshot_re, 0), 1,
   'without spock.failover_slots_database the worker warns once');

# Open a transaction on n1 that stays open; the marker tells them apart.
# It takes an xid but makes no change: a change would put it in n1's
# reorder buffer and hold n1's restart_lsn before it, where decoding is
# consistent anyway.  With only an xid, restart_lsn moves on to a
# running_xacts record that lists it, and decoding from there on the
# standby cannot be consistent until it ends.
sub open_transaction {
    my ($marker) = @_;
    psql_background(1, "BEGIN; SELECT pg_current_xact_id(); SELECT pg_sleep(600 + $marker); COMMIT");
    ok(poll_query_until(1, "SELECT count(*) FROM pg_stat_activity
                            WHERE backend_xid IS NOT NULL
                              AND query LIKE '%pg_sleep(600 + $marker)%'
                              AND pid <> pg_backend_pid()", '1', 30),
       "transaction T$marker is open on n1");
}

# Commit rows that reach n2, so n1's slot confirms past the open
# transaction's start while its restart_lsn stays before it, and wait for
# the standby's copy to follow.
sub confirm_past_open_transaction {
    my ($label) = @_;
    insert_rows(100);
    my $target = scalar_query(1, "SELECT pg_current_wal_lsn()");
    ok(wait_with_step(60, sub { psql_or_bail(1, "CHECKPOINT") }, sub {
           scalar_query(1, "SELECT confirmed_flush_lsn >= '$target'::pg_lsn
                            FROM pg_replication_slots WHERE slot_name = '$slot'") eq 't';
       }),
       "$label: n1's slot confirmed past the open transaction's start");
    ok(poll_query_until('sb1', "SELECT confirmed_flush_lsn >= '$target'::pg_lsn
                                FROM pg_replication_slots WHERE slot_name = '$slot'", 't', 60),
       "$label: the standby's copy followed");
}

# ---------------------------------------------------------------------------
note('T1 open: the copy carries a restart_lsn decoding cannot start from');
# ---------------------------------------------------------------------------
open_transaction(1);
my $t1_lsn = scalar_query(1, "SELECT pg_current_wal_lsn()");
confirm_past_open_transaction('T1');

# The copy must also carry a restart_lsn from after T1 took its xid, which
# is a running_xacts record that lists it, before decoding on the standby
# starts there.
my $primary_restart;
ok(wait_with_step(60, sub { psql_or_bail(1, "CHECKPOINT") }, sub {
       $primary_restart = scalar_query(1,
           "SELECT restart_lsn FROM pg_replication_slots WHERE slot_name = '$slot'");
       return $primary_restart ne '' && scalar_query(1,
           "SELECT '$primary_restart'::pg_lsn > '$t1_lsn'::pg_lsn") eq 't';
   }),
   "T1: n1's restart_lsn moved past the start of T1");
# A copy's restart_lsn is lowered to the oldest among all synchronized
# slots, so the canary has to move past T1 as well.
ok(wait_with_step(60, sub { advance_canary() if $have_test_decoding }, sub {
       scalar_query('sb1', "SELECT restart_lsn >= '$primary_restart'::pg_lsn
                            FROM pg_replication_slots WHERE slot_name = '$slot'") eq 't';
   }),
   "T1: the standby's copy carries that restart_lsn");

# ---------------------------------------------------------------------------
note('a database the worker cannot connect to');
# ---------------------------------------------------------------------------
# The first attempt fails, and the worker the postmaster starts in its
# place goes on without a database, says so, and keeps the copies
# synchronized without the snapshot check.
set_guc('sb1', 'spock.failover_slots_database', 'fs_late_db', restart => 1);
ok(wait_for_log('sb1', qr/spock_failover_slots worker is not connecting to database "fs_late_db"/, 0, 150),
   'the worker reports the database it could not connect to');
confirm_past_open_transaction('T1, without a database');
ok(log_matches('sb1', $no_snapshot_re, 0) >= 2,
   'the copy is reported as synchronized without a snapshot again');

# The database appears.  The worker notices, and the worker started in its
# place connects to it, with no restart of the server.
psql_or_bail(1, "CREATE DATABASE fs_late_db");
ok(poll_query_until('sb1', "SELECT datname FROM pg_stat_activity
                            WHERE backend_type = 'spock_failover_slots worker'",
                    'fs_late_db', 120),
   'the worker connects to the database once it exists');
is(log_matches('sb1', qr/spock_failover_slots worker is restarting to connect to database "fs_late_db"/, 0),
   1, 'the worker restarted once to connect to it');

# ---------------------------------------------------------------------------
note('the copy decoded on the standby');
# ---------------------------------------------------------------------------
# On PG17 the worker connected to fs_late_db could decode the copy too, and
# may have reported it.  Count the reports made from here on, with the
# server stopped so that neither worker adds one while counting.
my $inconsistent_re =
    qr/replication slot "\Q$slot\E" has no consistent snapshot on the standby/;
set_guc('sb1', 'spock.failover_slots_database', $db, no_reload => 1);
stop_standby('sb1');
my $inconsistent_before = log_matches('sb1', $inconsistent_re, 0);
start_standby('sb1');
ok(wait_with_step(60, sub { insert_rows(1); psql_or_bail(1, "CHECKPOINT") }, sub {
       log_matches('sb1', $inconsistent_re, 0) > $inconsistent_before;
   }),
   'the worker reports a copy that cannot be consistent while T1 is open');

# Decoding that copy would wait for T1 in the snapshot builder, and on a
# standby that wait ends only with T1.  The worker must skip it instead and
# go on with its passes: a slot n1 drops now is dropped on the standby too.
SKIP: {
    skip 'test_decoding is not installed', 1 unless $have_test_decoding;
    psql_or_bail(1, "SELECT pg_drop_replication_slot('$canary')");
    ok(wait_with_step(60, sub { insert_rows(1) }, sub {
           scalar_query('sb1', "SELECT count(*) FROM pg_replication_slots
                                WHERE slot_name = '$canary'") eq '0';
       }),
       "the copy of '$canary' is dropped while '$slot' waits for T1");
}

my $old_restart = scalar_query('sb1',
    "SELECT restart_lsn FROM pg_replication_slots WHERE slot_name = '$slot'");

# Once T1 ends, decoding on the standby becomes consistent and restart_lsn
# moves to a position where the standby saved a snapshot.
psql_or_bail(1, "SELECT pg_terminate_backend(pid) FROM pg_stat_activity
                  WHERE query LIKE '%pg_sleep(600 + 1)%' AND pid <> pg_backend_pid()");
ok(wait_with_step(90, sub { insert_rows(1); psql_or_bail(1, "CHECKPOINT") }, sub {
       scalar_query('sb1', "SELECT restart_lsn > '$old_restart'::pg_lsn
                            FROM pg_replication_slots WHERE slot_name = '$slot'") eq 't';
   }),
   'the copy moves on once T1 has ended');
is(log_matches('sb1', $inconsistent_re, 0), $inconsistent_before + 1,
   'the inconsistent copy was reported once');

# ---------------------------------------------------------------------------
note('T2 open, rows n2 does not receive, failover');
# ---------------------------------------------------------------------------
open_transaction(2);
confirm_past_open_transaction('T2');

psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1')");
ok(poll_query_until(1, "SELECT active FROM pg_replication_slots WHERE slot_name = '$slot'",
                    'f', 60),
   'the subscription is disabled');
insert_rows(100);
my $expected = scalar_query(1, "SELECT count(*) FROM snap_t");
ok(wait_for_standby_catchup('sb1', 60), 'the standby replayed every commit');

stop_node(1, mode => 'immediate');
promote_standby('sb1');
ok(poll_query_until('sb1', "SELECT pg_is_in_recovery()", 'f', 30), 'the standby is promoted');
is(scalar_query('sb1', "SELECT count(*) FROM snap_t"), $expected,
   'the promoted standby has every row n1 committed');

my $dsn = node_conninfo('sb1');
psql_or_bail(2, "SELECT spock.node_add_interface('n1', 'n1_promoted', '$dsn');
                 SELECT spock.sub_alter_interface('sub_n2_n1', 'n1_promoted');
                 SELECT spock.sub_enable('sub_n2_n1')");
sub_wait(2, 'sub_n2_n1');

# A row written after the promotion arrives only once decoding is past
# everything before it.
psql_or_bail('sb1', "INSERT INTO snap_t VALUES (-100, 'after')");
ok(wait_for_row(2, 'snap_t', 'id = -100', 120),
   'n2 receives a row written on the promoted standby');
is(scalar_query(2, "SELECT count(*) FROM snap_t WHERE id > 0"), $expected,
   "n2 has all $expected rows committed on n1 before the failover");

destroy_cluster('teardown');
done_testing();
