#!/usr/bin/env perl
#
# 610_slot_failover_native_synced_copy.pl - the worker takes over a natively synced copy
#
# tier: daily
#
# On PostgreSQL 17 a copy created by native slot synchronization keeps
# synced = true until a promotion, even after sync_replication_slots is
# turned off and the spock_failover_slots worker takes over.  PostgreSQL
# refuses to decode such a slot on a standby from any process but its own
# slot sync, so the worker must not try: with spock.failover_slots_database
# set it used to fail on every pass and stop synchronizing every slot.  It
# must keep synchronizing the copy by copying positions and say why once.
# Nor can a standby drop such a copy once the primary drops the slot: the
# worker must leave it, say so once, and go on.
#
# Native slot sync and the spock worker coexist on PostgreSQL 17 only.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster create_standby pg_major
                 psql_or_bail scalar_query sub_create set_guc
                 poll_query_until log_matches get_test_config);

plan skip_all => 'native slot sync with the spock worker exists only on PostgreSQL 17'
    unless pg_major() == 17;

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
ok(poll_query_until(1, "SELECT active AND failover FROM pg_replication_slots
                        WHERE slot_name = '$slot'", 't', 30),
   "failover slot '$slot' is active on n1");
psql_or_bail(1, "CREATE TABLE synced_t (id serial PRIMARY KEY, pad text)");

sub insert_rows {
    my ($n) = @_;
    psql_or_bail(1, "INSERT INTO synced_t (pad) SELECT 'x' FROM generate_series(1, $n)");
}

# ---------------------------------------------------------------------------
note('a copy made by native slot sync');
# ---------------------------------------------------------------------------
create_standby(1, name => 'sb1',
               conf => "hot_standby_feedback = on\nsync_replication_slots = on\n"
                     . "spock.failover_slots_database = '$db'\n",
               primary_conninfo => "dbname=$db");
ok(wait_with_step(120, sub { insert_rows(1); psql_or_bail(1, "CHECKPOINT") }, sub {
       scalar_query('sb1', "SELECT synced AND NOT temporary FROM pg_replication_slots
                            WHERE slot_name = '$slot'") eq 't';
   }),
   "native slot sync created a synced copy of '$slot'");

# ---------------------------------------------------------------------------
note('the spock worker takes over');
# ---------------------------------------------------------------------------
set_guc('sb1', 'sync_replication_slots', 'off');

# Two rounds, so the worker has to move the copy on more than one pass.
for my $round (1 .. 2) {
    insert_rows(100);
    my $target = scalar_query(1, "SELECT pg_current_wal_lsn()");
    ok(wait_with_step(60, sub { psql_or_bail(1, "CHECKPOINT") }, sub {
           scalar_query(1, "SELECT confirmed_flush_lsn >= '$target'::pg_lsn
                            FROM pg_replication_slots WHERE slot_name = '$slot'") eq 't';
       }),
       "round $round: n1's slot confirmed the new rows");
    ok(poll_query_until('sb1', "SELECT confirmed_flush_lsn >= '$target'::pg_lsn
                                FROM pg_replication_slots WHERE slot_name = '$slot'", 't', 60),
       "round $round: the spock worker moved the synced copy");
}
is(log_matches('sb1', qr/cannot use replication slot "\Q$slot\E" for logical decoding/, 0),
   0, 'the worker did not try to decode the synced copy');
is(log_matches('sb1', qr/replication slot "\Q$slot\E" is synchronized without a consistent snapshot/, 0),
   1, 'the worker said once why the copy is not decoded');

# ---------------------------------------------------------------------------
note('the primary drops the slot');
# ---------------------------------------------------------------------------
psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1')");
ok(poll_query_until(1, "SELECT active FROM pg_replication_slots WHERE slot_name = '$slot'",
                    'f', 60),
   "slot '$slot' is inactive on n1 with the subscription disabled");
psql_or_bail(1, "SELECT pg_drop_replication_slot('$slot')");

my $kept_re = qr/not dropping replication slot "\Q$slot\E": the primary no longer has it/;
ok(wait_with_step(60, sub { insert_rows(1) }, sub { log_matches('sb1', $kept_re, 0) > 0 }),
   'the worker reports the copy it cannot drop');
is(scalar_query('sb1', "SELECT count(*) FROM pg_replication_slots
                        WHERE slot_name = '$slot' AND synced AND NOT temporary"),
   '1', 'the synced copy is still there');

# A few more passes: reported once, and the worker is still the same one.
# The worker's pass is one second; there is nothing to poll for in a pass
# that does nothing, so give it several.
my $worker_pid = scalar_query('sb1',
    "SELECT pid FROM pg_stat_activity WHERE backend_type = 'spock_failover_slots worker'");
sleep(5);
is(log_matches('sb1', $kept_re, 0), 1, 'the copy was reported once');
is(log_matches('sb1', qr/cannot drop replication slot "\Q$slot\E"/, 0), 0,
   'the worker did not try to drop it');
is(scalar_query('sb1',
    "SELECT pid FROM pg_stat_activity WHERE backend_type = 'spock_failover_slots worker'"),
   $worker_pid, 'the worker kept running');

destroy_cluster('teardown');
done_testing();
