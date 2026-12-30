#!/usr/bin/env perl
#
# 602_slot_status_view.pl - spock.slot_status and slot groups on a provider
#
# tier: pr
#
# spock.slot_status is the provider's view of its replication slots: one row
# per spock_output slot of the database with the walsender serving it, its
# positions, the WAL it holds back and the decoding statistics.  Slots whose
# names end in _<digit> form a slot group, where each transaction is sent
# by one member only; spock.get_slot_groups() reports the groups and the
# view joins them in.  This test drives a subscription through its states
# and checks what the view shows at each, then makes a group of two
# subscriptions and checks that the group is reported and that rows arrive
# exactly once.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster psql_or_bail scalar_query
                 query_rows sub_create sub_drop sub_wait wait_for_sub_status
                 poll_query_until sync_nodes wait_for_table_count
                 repset_add_table);

create_cluster(2, 'two nodes');

# ---------------------------------------------------------------------------
note('an empty view');
# ---------------------------------------------------------------------------
is(scalar_query(1, "SELECT count(*) FROM spock.slot_status"), '0',
   'a provider without subscribers has no slot status row');
is(scalar_query(1, "SELECT count(*) FROM spock.get_slot_groups()"), '0',
   'and no slot group');

# ---------------------------------------------------------------------------
note('one subscription');
# ---------------------------------------------------------------------------
psql_or_bail(1, "CREATE TABLE status_t (id int PRIMARY KEY, v text)");
sub_create(2, 'sub_n2_n1', 1);
my $slot = scalar_query(2,
    "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n2_n1'");

ok(poll_query_until(1, "SELECT count(*) FROM spock.slot_status WHERE slot_name = '$slot'
                        AND active AND state = 'streaming'", '1', 30),
   'the subscription slot shows as active and streaming');
my ($row) = query_rows(1,
    "SELECT client_name = slot_name, active_pid IS NOT NULL,
            restart_lsn IS NOT NULL, confirmed_flush_lsn IS NOT NULL,
            retained_wal_bytes >= 0, pending_wal_bytes >= 0,
            wal_status, temporary, two_phase, slot_group_name IS NULL
       FROM spock.slot_status WHERE slot_name = '$slot'");
is_deeply($row, ['t', 't', 't', 't', 't', 't', 'reserved', 'f', 'f', 't'],
          'the walsender, positions and WAL retention of the slot are shown');

is(scalar_query(1, "SELECT count(*) FROM spock.slot_status"), '1',
   'only the spock slot of this database is listed');
psql_or_bail(1, "SELECT pg_create_physical_replication_slot('phys_slot')");
is(scalar_query(1, "SELECT count(*) FROM spock.slot_status"), '1',
   'a physical slot is not listed');
psql_or_bail(1, "SELECT pg_drop_replication_slot('phys_slot')");

# ---------------------------------------------------------------------------
note('positions follow replication');
# ---------------------------------------------------------------------------
my $before = scalar_query(1,
    "SELECT confirmed_flush_lsn FROM spock.slot_status WHERE slot_name = '$slot'");
psql_or_bail(1, "INSERT INTO status_t SELECT g, 'x' FROM generate_series(1, 100) g");
ok(sync_nodes(1, 2), 'the rows reach n2');
ok(poll_query_until(1, "SELECT confirmed_flush_lsn > '$before'::pg_lsn
                        FROM spock.slot_status WHERE slot_name = '$slot'", 't', 30),
   'confirmed_flush_lsn moved past the rows');
ok(poll_query_until(1, "SELECT decoded_txns >= 1 AND decoded_bytes > 0
                        FROM spock.slot_status WHERE slot_name = '$slot'", 't', 30),
   'the decoding statistics count the transaction');
ok(poll_query_until(1, "SELECT pending_wal_bytes < 1048576
                        FROM spock.slot_status WHERE slot_name = '$slot'", 't', 30),
   'little WAL is pending once the subscriber confirmed');

# ---------------------------------------------------------------------------
note('a disabled subscription');
# ---------------------------------------------------------------------------
psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1')");
ok(poll_query_until(1, "SELECT NOT active AND active_pid IS NULL AND client_name IS NULL
                        AND state IS NULL FROM spock.slot_status
                        WHERE slot_name = '$slot'", 't', 30),
   'the slot shows as inactive without a walsender');
my $pending = scalar_query(1,
    "SELECT pending_wal_bytes FROM spock.slot_status WHERE slot_name = '$slot'");
psql_or_bail(1, "INSERT INTO status_t SELECT g, 'y' FROM generate_series(101, 200) g");
ok(poll_query_until(1, "SELECT pending_wal_bytes > $pending
                        FROM spock.slot_status WHERE slot_name = '$slot'", 't', 30),
   'pending_wal_bytes grows while the subscriber is away');
psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1')");
sub_wait(2, 'sub_n2_n1');
ok(wait_for_table_count(2, 'status_t', 200, 30), 'the subscriber catches up');

# ---------------------------------------------------------------------------
note('a slot group of two subscriptions');
# ---------------------------------------------------------------------------
# Two subscriptions whose names end in _0 and _1 get slots that end the same
# way and so form one group, in which each transaction is sent once.
sub_drop(2, 'sub_n2_n1');
ok(poll_query_until(1, "SELECT count(*) FROM spock.slot_status", '0', 30),
   'the dropped subscription left no slot');

psql_or_bail(1, "SELECT spock.repset_create('grp')");
psql_or_bail(1, "CREATE TABLE grp_t (id int PRIMARY KEY, v text)");
repset_add_table(1, 'grp', 'grp_t');
psql_or_bail(2, "CREATE TABLE grp_t (id int PRIMARY KEY, v text)");
sub_create(2, 'group_sub_0', 1, repsets => ['grp'], sync_structure => 0,
           sync_data => 0, wait => 0);
sub_create(2, 'group_sub_1', 1, repsets => ['grp'], sync_structure => 0,
           sync_data => 0, wait => 0);
sub_wait(2, 'group_sub_0');
sub_wait(2, 'group_sub_1');

my $group = scalar_query(2,
    "SELECT regexp_replace(sub_slot_name, '_[0-9]\$', '') FROM spock.subscription
      WHERE sub_name = 'group_sub_0'");
ok(poll_query_until(1, "SELECT members FROM spock.get_slot_groups()
                        WHERE slot_group_name = '$group'", '2', 30),
   "get_slot_groups() reports group '$group' with two members");
is(scalar_query(1, "SELECT count(*) FROM spock.slot_status
                    WHERE slot_group_name = '$group' AND slot_group_members = 2"),
   '2', 'both slots of the group show the group in slot_status');

for my $i (1 .. 20) {
    psql_or_bail(1, "INSERT INTO grp_t VALUES ($i, 'row $i')");
}
ok(wait_for_table_count(2, 'grp_t', 20, 30), 'the subscriber received every row');
is(scalar_query(2, "SELECT count(*) FROM grp_t"), '20',
   'each transaction was sent by one member of the group only');
ok(poll_query_until(1, "SELECT last_lsn IS NOT NULL AND last_commit_ts IS NOT NULL
                        FROM spock.get_slot_groups() WHERE slot_group_name = '$group'",
                    't', 30),
   'the group remembers the last transaction it sent');

sub_drop(2, 'group_sub_1');
ok(poll_query_until(1, "SELECT members FROM spock.get_slot_groups()
                        WHERE slot_group_name = '$group'", '1', 30),
   'the group has one member once a subscription is dropped');

destroy_cluster('teardown');
done_testing();
