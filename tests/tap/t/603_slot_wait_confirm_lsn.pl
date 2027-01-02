#!/usr/bin/env perl
#
# 603_slot_wait_confirm_lsn.pl - spock.wait_slot_confirm_lsn() on a provider
#
# tier: pr
#
# spock.wait_slot_confirm_lsn(slot, target) blocks until the named slot, or
# every slot when none is named, has a confirmed_flush_lsn past the target;
# without a target it uses the session's last commit.  Scripts call it to
# know that a subscriber has what the provider committed.  This test checks
# that the call returns once the subscriber confirmed, that it waits while
# the subscriber is away and returns when it is back, and that there is no
# timeout of its own, so statement_timeout ends a wait that cannot finish.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster psql psql_or_bail psql_fails
                 scalar_query sub_create poll_query_until psql_background
                 psql_background_wait wait_for_sub_status);

create_cluster(2, 'two nodes');
psql_or_bail(1, "CREATE TABLE wait_t (id int PRIMARY KEY)");
sub_create(2, 'sub_n2_n1', 1);
my $slot = scalar_query(2,
    "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n2_n1'");

# ---------------------------------------------------------------------------
note('a wait that is already satisfied');
# ---------------------------------------------------------------------------
my ($rc, $out, $err) = psql(1, "SELECT spock.wait_slot_confirm_lsn(NULL, '0/1'::pg_lsn)");
is($rc, 0, 'waiting for a position every slot has passed returns at once');
($rc) = psql(1, "SELECT spock.wait_slot_confirm_lsn('$slot', '0/1'::pg_lsn)");
is($rc, 0, 'so does waiting for one named slot');

# ---------------------------------------------------------------------------
note('a wait for this session\'s commit');
# ---------------------------------------------------------------------------
# Without a target the function waits for the session's last commit, so the
# row is on the subscriber when the call returns.
psql_or_bail(1, "INSERT INTO wait_t VALUES (1);
                 SELECT spock.wait_slot_confirm_lsn(NULL, NULL)");
is(scalar_query(2, "SELECT count(*) FROM wait_t WHERE id = 1"), '1',
   'the row is on the subscriber once the wait without a target returns');
psql_or_bail(1, "INSERT INTO wait_t VALUES (2);
                 SELECT spock.wait_slot_confirm_lsn('$slot', NULL)");
is(scalar_query(2, "SELECT count(*) FROM wait_t WHERE id = 2"), '1',
   'the same with the slot named');
psql_or_bail(1, "INSERT INTO wait_t VALUES (3);
                 SELECT spock.wait_slot_confirm_lsn(NULL, pg_current_wal_lsn())");
is(scalar_query(2, "SELECT count(*) FROM wait_t WHERE id = 3"), '1',
   'and with the current WAL position as the target');

# ---------------------------------------------------------------------------
note('a wait while the subscriber is away');
# ---------------------------------------------------------------------------
psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1')");
ok(poll_query_until(1, "SELECT NOT active FROM pg_replication_slots
                        WHERE slot_name = '$slot'", 't', 30),
   'the subscriber disconnected');
psql_or_bail(1, "INSERT INTO wait_t VALUES (4)");
my $pid = psql_background(1,
    "SELECT spock.wait_slot_confirm_lsn('$slot', pg_current_wal_lsn()) AS waited");
ok(poll_query_until(1, "SELECT count(*) FROM pg_stat_activity
                        WHERE query LIKE '%AS waited%' AND state = 'active'
                          AND pid <> pg_backend_pid()", '1', 30),
   'the wait is blocked while the subscriber is away');
ok(!psql_background_wait($pid, 3), 'and has not returned after 3 seconds');
psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1')");
ok(psql_background_wait($pid, 60), 'the wait returns once the subscriber is back');
is(scalar_query(2, "SELECT count(*) FROM wait_t WHERE id = 4"), '1',
   'and the row it waited for is on the subscriber');

# ---------------------------------------------------------------------------
note('no timeout of its own');
# ---------------------------------------------------------------------------
# A slot that does not exist never confirms anything; the function does not
# raise an error for it, so that a wait survives a subscription restart,
# and statement_timeout is what ends the wait.
psql_fails(1, "SET statement_timeout = '2s';
               SELECT spock.wait_slot_confirm_lsn('no_such_slot', pg_current_wal_lsn())",
           qr/canceling statement due to statement timeout/,
           'statement_timeout ends a wait for a slot that does not exist');

destroy_cluster('teardown');
done_testing();
