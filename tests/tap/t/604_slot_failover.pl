#!/usr/bin/env perl
#
# 604_slot_failover.pl - a subscriber's slot survives a failover of its provider
#
# tier: pr
#
# A logical slot lives on the provider only; a physical standby promoted in
# its place would have none, and the subscriber could not resume.  Spock
# keeps a copy of each slot on the standby: on PostgreSQL 17 and later
# through native slot synchronization, for which spock creates its slots
# with the failover flag and sync_replication_slots does the copying; on
# 16 and older through the spock_failover_slots worker on the standby.
#
# n2 subscribes to n1 and n1 has a physical standby.  The test checks that
# the slot carries the flag the version needs, that the copy appears on the
# standby and follows the primary's slot, that the standby still answers
# read-only queries with spock loaded (a hot standby once hung in backend
# initialization), and that after n1 is stopped and the standby promoted,
# n2 resumes from the copy and receives what the new primary writes.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster create_standby promote_standby
                 stop_node pg_major psql psql_or_bail psql_fails scalar_query
                 sub_create sub_wait set_guc poll_query_until wait_for_row
                 wait_for_standby_catchup node_conninfo get_test_config);

# A backend that hangs while a standby initializes would stall the test;
# with a connection timeout it fails the check instead.
$ENV{PGCONNECT_TIMEOUT} = 10;

my $pg_major = pg_major();
my $db       = get_test_config()->{db_name};

create_cluster(2, 'two nodes');
psql_or_bail(1, "CREATE TABLE failover_t (id int PRIMARY KEY, v text)");
sub_create(2, 'sub_n2_n1', 1);
my $slot = scalar_query(2,
    "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n2_n1'");

# ---------------------------------------------------------------------------
note('the slot on the provider');
# ---------------------------------------------------------------------------
ok(poll_query_until(1, "SELECT active FROM pg_replication_slots
                        WHERE slot_name = '$slot'", 't', 30),
   "the subscription slot '$slot' is active on n1");
if ($pg_major >= 17) {
    is(scalar_query(1, "SELECT failover FROM pg_replication_slots WHERE slot_name = '$slot'"),
       't', 'the slot was created with the failover flag');
}
my $workers_on_primary = scalar_query(1,
    "SELECT count(*) FROM pg_stat_activity
      WHERE application_name = 'spock_failover_slots worker'");
if ($pg_major >= 18) {
    is($workers_on_primary, '0', 'no spock_failover_slots worker on PostgreSQL 18, native slot sync replaces it');
} else {
    is($workers_on_primary, '1', 'the spock_failover_slots worker is registered on every node');
}

# ---------------------------------------------------------------------------
note('a standby that synchronizes the slot');
# ---------------------------------------------------------------------------
# Native slot sync needs the database in primary_conninfo and hot standby
# feedback; the spock worker needs the feedback too.
my $conf = "hot_standby_feedback = on\n";
$conf .= "sync_replication_slots = on\n" if $pg_major >= 17;
create_standby(1, name => 'sb1', conf => $conf, primary_conninfo => "dbname=$db");
is(scalar_query('sb1', "SELECT pg_is_in_recovery()"), 't', 'the standby is in recovery');
ok(poll_query_until(1, "SELECT active FROM pg_replication_slots WHERE slot_name = 'sb1'",
                    't', 30),
   'the standby streams from n1 through its physical slot');

# PG17+: the walsender serving a failover slot waits for the standby to
# confirm before it sends a commit, so a promotion cannot lose one.
set_guc(1, 'synchronized_standby_slots', 'sb1') if $pg_major >= 17;

my $wait = $pg_major >= 17 ? 60 : 120;
ok(poll_query_until('sb1', "SELECT count(*) FROM pg_replication_slots
                            WHERE slot_name = '$slot' AND NOT temporary", '1', $wait),
   "the copy of '$slot' is on the standby and persistent");
if ($pg_major >= 17) {
    ok(poll_query_until('sb1', "SELECT synced AND failover FROM pg_replication_slots
                                WHERE slot_name = '$slot'", 't', 30),
       'the copy is marked synced and keeps the failover flag');
    is(scalar_query('sb1', "SELECT invalidation_reason IS NULL FROM pg_replication_slots
                            WHERE slot_name = '$slot'"),
       't', 'the copy is not invalidated');
}
my $workers_on_standby = scalar_query('sb1',
    "SELECT count(*) FROM pg_stat_activity
      WHERE application_name = 'spock_failover_slots worker'");
is($workers_on_standby, $pg_major >= 18 ? '0' : '1',
   $pg_major >= 18 ? 'no spock worker on the PostgreSQL 18 standby'
                   : 'the spock worker runs on the standby');

# ---------------------------------------------------------------------------
note('the copy follows the provider');
# ---------------------------------------------------------------------------
psql_or_bail(1, "INSERT INTO failover_t VALUES (1, 'before failover')");
ok(wait_for_row(2, 'failover_t', "id = 1", 30), 'n2 receives a row from n1');
my $confirmed = scalar_query(1,
    "SELECT confirmed_flush_lsn FROM pg_replication_slots WHERE slot_name = '$slot'");
ok(poll_query_until('sb1', "SELECT confirmed_flush_lsn >= '$confirmed'::pg_lsn
                            FROM pg_replication_slots WHERE slot_name = '$slot'",
                    't', $wait),
   "the copy's confirmed_flush_lsn reached the primary slot's $confirmed");

# ---------------------------------------------------------------------------
note('the standby answers read-only queries');
# ---------------------------------------------------------------------------
ok(wait_for_standby_catchup('sb1', 60), 'the standby replayed the row');
my ($rc, $out, $err) = psql('sb1', "SELECT v FROM failover_t WHERE id = 1");
is($rc, 0, 'a user table query is answered within the connection timeout');
is($out, 'before failover', 'and returns the replayed row');
($rc, $out) = psql('sb1', "SELECT count(*) FROM spock.node");
is($rc, 0, 'a spock catalog query is answered');
is($out, '1', 'and shows the node the primary registered');
psql_fails('sb1', "INSERT INTO failover_t VALUES (999, 'must fail')",
           qr/cannot execute INSERT in a read-only transaction/,
           'a write is rejected on the standby');

# ---------------------------------------------------------------------------
note('failover: n1 stops, the standby is promoted, n2 follows it');
# ---------------------------------------------------------------------------
stop_node(1);
promote_standby('sb1');
ok(poll_query_until('sb1', "SELECT pg_is_in_recovery()", 'f', 30),
   'the standby is promoted');
is(scalar_query('sb1', "SELECT count(*) FROM pg_replication_slots
                        WHERE slot_name = '$slot' AND NOT temporary"),
   '1', 'the promoted node kept the slot');

# The subscriber is disabled before its interface changes so that the apply
# worker's reconnect attempts cannot race with the new DSN.
psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1')");
ok(poll_query_until(2, "SELECT count(*) FROM pg_stat_activity
                        WHERE application_name LIKE 'spock apply %'", '0', 30),
   'the apply worker stopped');
my $promoted_dsn = node_conninfo('sb1');
psql_or_bail(2, "SELECT spock.node_add_interface('n1', 'n1_promoted', '$promoted_dsn');
                 SELECT spock.sub_alter_interface('sub_n2_n1', 'n1_promoted');
                 SELECT spock.sub_enable('sub_n2_n1')");
sub_wait(2, 'sub_n2_n1');
ok(poll_query_until('sb1', "SELECT count(*) FROM pg_stat_replication", '1', 60),
   'n2 connected to the promoted node');

psql_or_bail('sb1', "INSERT INTO failover_t VALUES (2, 'after failover')");
ok(wait_for_row(2, 'failover_t', "id = 2", 60),
   'n2 receives a row written on the promoted node');
is(scalar_query(2, "SELECT count(*) FROM failover_t"), '2',
   'n2 has every row from before and after the failover');
is(scalar_query(2, "SELECT count(*) FROM spock.exception_log"), '0',
   'nothing was logged as an exception on n2');

destroy_cluster('teardown');
done_testing();
