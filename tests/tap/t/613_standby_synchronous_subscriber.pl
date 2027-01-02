#!/usr/bin/env perl
#
# 613_standby_synchronous_subscriber.pl - a subscriber named in synchronous_standby_names
#
# tier: pr
#
# The output plugin waits for the synchronous standbys to confirm a commit
# before it sends the commit to a subscriber, so that a failover to a
# physical standby cannot forget a transaction a spock node already has.
# When the subscriber is itself the synchronous standby, the commit can
# only be confirmed after it has been sent, and the wait never ended: the
# session that committed waited with the walsender.  Two nodes that name
# each other's subscription deadlocked the same way through the apply
# worker's feedback hold, which must not be queued for a subscriber of
# another node, since it is no failover target.
#
# The subscriber must not be sent a commit early either.  With
# 'FIRST 1 (physical, subscriber)' the physical standby is the one that
# has to confirm, and the subscriber takes over only when that standby is
# gone; with 'FIRST 1 (subscriber, physical)' the same holds while the
# subscriber is away and catching up.
#
# Each write that could wait runs in the background and the test polls for
# it, so a commit that waits for ever fails a check instead of hanging the
# test.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster create_standby stop_standby
                 psql psql_or_bail scalar_query sub_create sub_wait set_guc
                 reset_guc poll_query_until sync_nodes psql_background
                 psql_background_wait standby_walreceiver_pid
                 get_test_config);

my $db = get_test_config()->{db_name};
my $frozen;    # the walreceiver pid of the physical standby while stopped
my $cluster_up = 1;

# When the test dies, do not leave the walreceiver stopped, and do not leave
# a node waiting for a synchronous standby while the cluster is taken down.
END {
    local $?;
    kill('CONT', $frozen) if $frozen;
    for my $n ($cluster_up ? (1, 2) : ()) {
        psql($n, "ALTER SYSTEM RESET synchronous_standby_names; SELECT pg_reload_conf()");
    }
}

create_cluster(2, 'two nodes');
sub_create(2, 'sub_n2_n1', 1, sync_structure => 0, sync_data => 0);
psql_or_bail(1, "CREATE TABLE sync_t (id int PRIMARY KEY); INSERT INTO sync_t VALUES (1)");
ok(sync_nodes(1, 2), 'n2 replicates from n1');

# The apply worker connects with its slot name as application_name.
my $slot = scalar_query(2,
    "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n2_n1'");

sub sync_state_of {
    my ($node, $name) = @_;
    return "SELECT sync_state FROM pg_stat_replication WHERE application_name = '$name'";
}

# ---------------------------------------------------------------------------
note('the subscriber is the synchronous standby');
# ---------------------------------------------------------------------------
set_guc(1, 'synchronous_standby_names', $slot);
ok(poll_query_until(1, sync_state_of(1, $slot), 'sync', 30),
   "n2's apply worker is the synchronous standby of n1");

my $pid = psql_background(1, "INSERT INTO sync_t VALUES (2)");
ok(psql_background_wait($pid, 20), 'a commit on n1 returns');
ok(poll_query_until(2, "SELECT count(*) FROM sync_t WHERE id = 2", '1', 20), 'and is on n2');
is(scalar_query(1, "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'SyncRep'"),
   '0', 'nothing on n1 waits for synchronous replication');

# ---------------------------------------------------------------------------
note('the subscriber away and back');
# ---------------------------------------------------------------------------
# A subscriber that reconnects is behind, and its walsender is not counted
# as a synchronous standby until it has caught up.  It must still be sent
# what it missed.
psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1')");
ok(poll_query_until(1, "SELECT count(*) FROM pg_stat_replication WHERE application_name = '$slot'",
                    '0', 30),
   "n2's walsender exited");
psql_or_bail(1, "SET synchronous_commit = local; INSERT INTO sync_t VALUES (3)");
psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1')");
ok(poll_query_until(2, "SELECT count(*) FROM sync_t WHERE id = 3", '1', 30),
   'n2 is sent a commit it missed while it was away');
ok(poll_query_until(1, sync_state_of(1, $slot), 'sync', 30),
   'n2 is the synchronous standby again');

# ---------------------------------------------------------------------------
note('two nodes that name each other');
# ---------------------------------------------------------------------------
# The table exists on both nodes without replicating the DDL, and is in the
# default replication set of both.
for my $n (1, 2) {
    psql_or_bail($n, "SET spock.enable_ddl_replication = off;
                      CREATE TABLE mut_t (id int PRIMARY KEY, src int);
                      SELECT spock.repset_add_table('default', 'mut_t')");
}
sub_create(1, 'sub_n1_n2', 2, sync_structure => 0, sync_data => 0);
my $slot_on_n1 = scalar_query(1,
    "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n1_n2'");
set_guc(2, 'synchronous_standby_names', $slot_on_n1);
ok(poll_query_until(2, sync_state_of(2, $slot_on_n1), 'sync', 30),
   "n1's apply worker is the synchronous standby of n2");

sub write_both {
    my ($id) = @_;
    my @pids = map { psql_background($_, "INSERT INTO mut_t VALUES ($id + $_, $_)") } (1, 2);
    my $returned = 1;
    $returned &&= psql_background_wait($_, 30) for @pids;
    my $on1 = poll_query_until(1, "SELECT count(*) FROM mut_t WHERE id IN ($id + 1, $id + 2)", '2', 30);
    my $on2 = poll_query_until(2, "SELECT count(*) FROM mut_t WHERE id IN ($id + 1, $id + 2)", '2', 30);
    return $returned && $on1 && $on2;
}
ok(write_both(10), 'commits on both nodes return and replicate');

# A restarted apply worker queues a startup hold when a synchronous standby
# is configured.  Stop both apply workers and write WAL on both nodes while
# they are down, then start them together: each node's startup hold lies
# beyond anything the other node confirmed, and has to wait for feedback
# that the other node's apply worker holds back in turn.  The commits run
# with synchronous_commit = local, as there is no standby to confirm them
# while the other node's apply worker is down.
my %sub  = (1 => 'sub_n1_n2', 2 => 'sub_n2_n1');
my %slot = (1 => $slot, 2 => $slot_on_n1);    # served by the node
for my $n (1, 2) {
    psql_or_bail($n, "SET synchronous_commit = local; SELECT spock.sub_disable('$sub{$n}')");
}
for my $n (1, 2) {
    my $other = 3 - $n;
    ok(poll_query_until($n, "SELECT count(*) FROM pg_stat_replication
                             WHERE application_name = '$slot{$n}'", '0', 60),
       "the apply worker of n$other is gone from n$n");
}
for my $n (1, 2) {
    psql_or_bail($n, "SELECT pg_logical_emit_message(false, 'mutual', 'x')");
}
for my $n (1, 2) {
    psql_or_bail($n, "SET synchronous_commit = local; SELECT spock.sub_enable('$sub{$n}')");
}
for my $n (1, 2) {
    ok(poll_query_until($n, "SELECT count(*) FROM pg_stat_activity
                             WHERE application_name LIKE 'spock apply %' AND datname = '$db'",
                        '1', 60),
       "the apply worker started on n$n");
}
ok(write_both(20), 'commits on both nodes return after the apply workers restart');
for my $n (1, 2) {
    is(scalar_query($n, "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'SyncRep'"),
       '0', "nothing on n$n waits for synchronous replication");
}

# n2 no longer names a standby; the subscription it served is dropped with
# a commit that does not wait.
reset_guc(2, 'synchronous_standby_names');
psql_or_bail(1, "SET synchronous_commit = local; SELECT spock.sub_drop('sub_n1_n2')");

# ---------------------------------------------------------------------------
note('a physical standby ahead of the subscriber');
# ---------------------------------------------------------------------------
create_standby(1, name => 'physical', primary_conninfo => 'application_name=physical');
set_guc(1, 'synchronous_standby_names', qq{FIRST 1 (physical, "$slot")});
ok(poll_query_until(1, "SELECT string_agg(sync_state, ',' ORDER BY application_name)
                        FROM pg_stat_replication
                        WHERE application_name IN ('physical', '$slot')",
                    $slot lt 'physical' ? 'potential,sync' : 'sync,potential', 30),
   'the physical standby is synchronous and n2 a potential one');

# Stop the standby from confirming, and commit without waiting for it.  The
# walsender of n2 has its own synchronous_commit and must wait.
$frozen = standby_walreceiver_pid('physical', 30);
like($frozen, qr/^\d+$/, 'the standby has a walreceiver');
kill('STOP', $frozen);
psql_or_bail(1, "SET synchronous_commit = local; INSERT INTO sync_t VALUES (4)");
ok(poll_query_until(1, "SELECT count(*) FROM pg_stat_activity
                        WHERE application_name = '$slot' AND wait_event = 'Extension'", '1', 30),
   "n2's walsender waits for the physical standby");
is(scalar_query(2, "SELECT count(*) FROM sync_t WHERE id = 4"), '0',
   'n2 does not have a commit the physical standby has not confirmed');
kill('CONT', $frozen);
$frozen = undef;
ok(poll_query_until(2, "SELECT count(*) FROM sync_t WHERE id = 4", '1', 30),
   'n2 has it once the physical standby confirms');

# ---------------------------------------------------------------------------
note('the subscriber ahead of the physical standby, and away');
# ---------------------------------------------------------------------------
# While n2 catches up, the physical standby is the synchronous one, so n2
# must not be sent a commit that standby does not have.
set_guc(1, 'synchronous_standby_names', qq{FIRST 1 ("$slot", physical)});
ok(poll_query_until(1, sync_state_of(1, $slot), 'sync', 30),
   'n2 is the synchronous standby when it is named first');
psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1')");
ok(poll_query_until(1, "SELECT count(*) FROM pg_stat_replication WHERE application_name = '$slot'",
                    '0', 30),
   "n2's walsender exited");
ok(poll_query_until(1, sync_state_of(1, 'physical'), 'sync', 30),
   'the physical standby is synchronous while n2 is away');

$frozen = standby_walreceiver_pid('physical', 30);
kill('STOP', $frozen);
psql_or_bail(1, "SET synchronous_commit = local; INSERT INTO sync_t VALUES (5)");
psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1')");
ok(poll_query_until(1, "SELECT count(*) FROM pg_stat_activity
                        WHERE application_name = '$slot' AND wait_event = 'Extension'", '1', 30),
   "n2's walsender waits for the physical standby while it catches up");
is(scalar_query(2, "SELECT count(*) FROM sync_t WHERE id = 5"), '0',
   'n2 is not sent a commit the physical standby has not confirmed');
kill('CONT', $frozen);
$frozen = undef;
ok(poll_query_until(2, "SELECT count(*) FROM sync_t WHERE id = 5", '1', 30),
   'n2 has it once the physical standby confirms');

# ---------------------------------------------------------------------------
note('without the physical standby');
# ---------------------------------------------------------------------------
stop_standby('physical');
ok(poll_query_until(1, sync_state_of(1, $slot), 'sync', 30),
   'n2 is the synchronous standby when the physical one is gone');
$pid = psql_background(1, "INSERT INTO sync_t VALUES (6)");
ok(psql_background_wait($pid, 20), 'a commit on n1 returns then');
ok(poll_query_until(2, "SELECT count(*) FROM sync_t WHERE id = 6", '1', 20), 'and is on n2');

# ---------------------------------------------------------------------------
note('asynchronous again');
# ---------------------------------------------------------------------------
reset_guc(1, 'synchronous_standby_names');
ok(poll_query_until(1, "SELECT current_setting('synchronous_standby_names')", '', 30),
   'n1 is asynchronous again');
psql_or_bail(1, "INSERT INTO sync_t VALUES (7)");
ok(sync_nodes(1, 2), 'n2 applies what n1 writes');
is(scalar_query(2, "SELECT count(*) FROM sync_t"), '7', 'n2 has every row');

$cluster_up = 0;
destroy_cluster('teardown');
done_testing();
