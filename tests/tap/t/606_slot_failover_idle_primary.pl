#!/usr/bin/env perl
#
# 606_slot_failover_idle_primary.pl - a slot copy becomes persistent on an idle primary
#
# tier: daily
#
# A new copy of a failover slot on a standby is a temporary slot until it
# can serve the primary's slot, and is dropped if the standby is promoted
# first.  A copy that starts ahead of the primary's slot has to wait for
# that slot to pass it, and a slot moves only to a running-xacts record,
# which an idle primary does not write.  Up to 5.0.14 every new copy
# started at the standby's own position, so on an idle primary it stayed
# temporary and an unplanned failover left the new primary without the
# slot.  The worker now starts the copy at the primary slot's restart_lsn
# when the standby still keeps that WAL, so the copy need not wait.
#
# n2 subscribes to n1, which has a physical standby; no transaction runs on
# n1 after the standby starts.  In the "idle" scenario n2 stays connected;
# in the "lagging" scenario n2 is away while the standby is built, so the
# primary's slot is older than the standby's redo pointer and the copy has
# to start ahead of it and is temporary until n2 reconnects and confirms.
# In both the copy becomes persistent, survives an unplanned failover, and
# n2 replicates from the promoted standby.
#
# The worker exists on PostgreSQL 17 and older only.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster create_standby promote_standby
                 stop_node pg_major psql_or_bail scalar_query sub_create
                 sub_wait poll_query_until wait_for_row log_offset log_since
                 node_conninfo get_test_config);

plan skip_all => 'the spock_failover_slots worker is not used on PostgreSQL 18 and later'
    if pg_major() >= 18;

my $db = get_test_config()->{db_name};

sub run_scenario {
    my ($mode) = @_;
    note("scenario: $mode primary");

    create_cluster(2, "[$mode] two nodes");
    psql_or_bail(1, "CREATE TABLE idle_t (id int PRIMARY KEY, v text)");
    sub_create(2, 'sub_n2_n1', 1);
    my $slot = scalar_query(2,
        "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n2_n1'");
    ok(poll_query_until(1, "SELECT active FROM pg_replication_slots
                            WHERE slot_name = '$slot'", 't', 30),
       "[$mode] slot '$slot' is active on n1");
    psql_or_bail(1, "INSERT INTO idle_t VALUES (1, 'before standby')");
    ok(wait_for_row(2, 'idle_t', 'id = 1', 30),
       "[$mode] n2 replicates from n1 before the standby exists");

    # With n2 away while the standby is built, the primary's slot stays
    # behind the backup's checkpoint, where the standby's redo pointer
    # starts, so the copy cannot start at the primary slot's position.
    if ($mode eq 'lagging') {
        psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1')");
        ok(poll_query_until(1, "SELECT active FROM pg_replication_slots
                                WHERE slot_name = '$slot'", 'f', 30),
           "[$mode] n2 disconnected from n1");
    }

    my $conf = "hot_standby_feedback = on\n"
             . "spock.failover_slots_naptime = 1s\n"
             . "spock.failover_slots_feedback_naptime = 1s\n";
    $conf .= "sync_replication_slots = off\n" if pg_major() >= 17;
    create_standby(1, name => 'sb1', conf => $conf, primary_conninfo => "dbname=$db");
    ok(poll_query_until(1, "SELECT active FROM pg_replication_slots WHERE slot_name = 'sb1'",
                        't', 30),
       "[$mode] the standby streams from n1");

    # Nothing happens on the primary from here on.  The worker creates the
    # copy on its first passes and has to make it persistent on its own.
    ok(poll_query_until('sb1', "SELECT count(*) FROM pg_replication_slots
                                WHERE slot_name = '$slot'", '1', 30),
       "[$mode] the worker created a copy of '$slot' on the standby");
    if ($mode eq 'lagging') {
        is(scalar_query('sb1', "SELECT temporary FROM pg_replication_slots
                                WHERE slot_name = '$slot'"),
           't', "[$mode] the copy is temporary while the primary's slot is behind it");
        psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1')");
    }
    ok(poll_query_until('sb1', "SELECT temporary FROM pg_replication_slots
                                WHERE slot_name = '$slot'", 'f', 60),
       "[$mode] the copy became persistent with no transaction on the primary");

    # Unplanned failover: n1 goes away, the standby is promoted, n2 is
    # pointed at it.
    stop_node(1, mode => 'immediate');
    promote_standby('sb1');
    ok(poll_query_until('sb1', "SELECT pg_is_in_recovery()", 'f', 30),
       "[$mode] the standby is promoted");
    # The worker drops a pending copy when it notices the promotion, which
    # it does on its next pass, one second away; a pass that drops nothing
    # leaves no trace to poll for, so give it a few.
    sleep(5);
    is(scalar_query('sb1', "SELECT count(*) FROM pg_replication_slots
                            WHERE slot_name = '$slot' AND NOT temporary"),
       '1', "[$mode] the promoted node kept the '$slot' slot");

    my $n2_log = log_offset(2);
    psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1')");
    ok(poll_query_until(2, "SELECT count(*) FROM pg_stat_activity
                            WHERE application_name LIKE 'spock apply %'", '0', 30),
       "[$mode] the apply worker stopped");
    my $dsn = node_conninfo('sb1');
    psql_or_bail(2, "SELECT spock.node_add_interface('n1', 'n1_promoted', '$dsn');
                     SELECT spock.sub_alter_interface('sub_n2_n1', 'n1_promoted');
                     SELECT spock.sub_enable('sub_n2_n1')");
    psql_or_bail('sb1', "INSERT INTO idle_t VALUES (3, 'after failover')");
    ok(wait_for_row(2, 'idle_t', 'id = 3', 60),
       "[$mode] n2 receives the row written after the failover");
    is(scalar_query(2, "SELECT count(*) FROM idle_t"), '2',
       "[$mode] n2 has every row written on n1 and on the promoted standby");
    unlike(log_since(2, $n2_log), qr/replication slot "\Q$slot\E" does not exist/,
           "[$mode] n2's apply worker never found the slot missing");

    destroy_cluster("[$mode] teardown");
}

run_scenario('idle');
run_scenario('lagging');

done_testing();
