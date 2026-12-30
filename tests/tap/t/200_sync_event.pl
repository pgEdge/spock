#!/usr/bin/env perl
#
# 200_sync_event.pl - sync events and waiting for them on a subscriber
#
# tier: pr
#
# spock.sync_event() writes a logical message at the provider and returns
# its LSN; spock.wait_for_sync_event() on a subscriber returns true once the
# subscription's replication origin has passed that LSN, so everything the
# provider committed before the event has been applied.  The test drives a
# provider and one subscriber: a non-transactional event, an event inside a
# committed transaction (its row is visible when the wait returns), an event
# inside a rolled-back transaction (never arrives), the timeout, waiting by
# node name and by node id, the errors for an unknown origin and a missing
# subscription, and a wait across a disabled subscription, which fails
# unless wait_if_disabled is set and then returns once the subscription is
# enabled again.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster sub_create psql_or_bail
                 psql_fails scalar_query sync_nodes poll_query_until
                 wait_for_sub_status psql_background psql_background_wait);

create_cluster(2, 'two-node cluster');
sub_create(2, 'sub_n2_n1', 1, sync_structure => 0, sync_data => 0);

psql_or_bail(1, "CREATE TABLE ev (id int PRIMARY KEY, v text)");
ok(sync_nodes(1, 2), 'the table reaches the subscriber');

my $lsn_re = qr{^[0-9A-F]+/[0-9A-F]+$}i;

note('sync_event() returns an LSN');
my $first = scalar_query(1, "SELECT spock.sync_event()");
like($first, $lsn_re, 'sync_event() returns an LSN');
my $second = scalar_query(1, "SELECT spock.sync_event()");
like($second, $lsn_re, 'a second sync_event() returns an LSN');
is(scalar_query(1, "SELECT '$second'::pg_lsn > '$first'::pg_lsn"), 't',
   'each sync event is later than the one before');

note('a non-transactional event');
psql_or_bail(1, "INSERT INTO ev VALUES (1, 'plain')");
my $lsn = scalar_query(1, "SELECT spock.sync_event()");
is(scalar_query(2, "CALL spock.wait_for_sync_event(NULL, 'n1', '$lsn', 30)"),
   't', 'wait_for_sync_event() returns true once the event has arrived');
is(scalar_query(2, "SELECT v FROM ev WHERE id = 1"), 'plain',
   'the row committed before the event is visible when the wait returns');
is(scalar_query(2, "CALL spock.wait_for_sync_event(NULL, 'n1', '$lsn', 30)"),
   't', 'waiting again for an event that has arrived returns at once');

my $n1_id = scalar_query(1, "SELECT node_id FROM spock.node_info()");
is(scalar_query(2, "CALL spock.wait_for_sync_event(NULL, ${n1_id}::oid, '$lsn', 30)"),
   't', 'the origin can be given by node id as well as by name');

note('an event inside a transaction');
$lsn = scalar_query(1, "BEGIN;
    INSERT INTO ev VALUES (2, 'committed');
    SELECT spock.sync_event(true);
    COMMIT");
like($lsn, $lsn_re, 'sync_event(true) returns an LSN inside a transaction');
is(scalar_query(2, "CALL spock.wait_for_sync_event(NULL, 'n1', '$lsn', 30)"),
   't', 'the transactional event arrives with its transaction');
is(scalar_query(2, "SELECT v FROM ev WHERE id = 2"), 'committed',
   'the row of that transaction is visible when the wait returns');

$lsn = scalar_query(1, "BEGIN;
    INSERT INTO ev VALUES (3, 'rolled back');
    SELECT spock.sync_event(true);
    ROLLBACK");
like($lsn, $lsn_re, 'sync_event(true) returns an LSN in a rolled-back transaction');
is(scalar_query(2, "CALL spock.wait_for_sync_event(NULL, 'n1', '$lsn', 2)"),
   'f', 'an event in a rolled-back transaction never arrives: the wait times out');
is(scalar_query(2, "SELECT count(*) FROM ev WHERE id = 3"), '0',
   'the rolled-back row is not on the subscriber');

note('timeout and errors');
is(scalar_query(2,
   "CALL spock.wait_for_sync_event(NULL, 'n1', 'FFFFFFFF/FFFFFFFF', 2)"),
   'f', 'the wait returns false after its timeout for an LSN not reached');
psql_fails(2, "CALL spock.wait_for_sync_event(NULL, 'no_such_node', '$lsn', 1)",
           qr/Origin node 'no_such_node' not found/,
           'an unknown origin name is an error');
psql_fails(1, "CALL spock.wait_for_sync_event(NULL, 'n1', '$lsn', 1)",
           qr/No subscription found for replication/,
           'an origin the node has no subscription from is an error');

note('a wait across a disabled subscription');
psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1')");
ok(wait_for_sub_status(2, 'sub_n2_n1', 'disabled'), 'the subscription is disabled');
psql_or_bail(1, "INSERT INTO ev VALUES (4, 'while_disabled')");
$lsn = scalar_query(1, "SELECT spock.sync_event()");
psql_fails(2, "CALL spock.wait_for_sync_event(NULL, 'n1', '$lsn', 30)",
           qr/has been disabled/,
           'by default the wait fails on a disabled subscription');

my $waiter = psql_background(2,
    "CALL spock.wait_for_sync_event(NULL, 'n1', '$lsn', 60, true)");
ok(poll_query_until(2,
    "SELECT count(*) FROM pg_stat_activity WHERE state = 'active' " .
    "AND query LIKE 'CALL spock.wait_for_sync_event%' AND pid <> pg_backend_pid()",
    '1'), 'with wait_if_disabled the wait blocks while the subscription is disabled');
is(scalar_query(2, "SELECT count(*) FROM ev WHERE id = 4"), '0',
   'nothing is applied while the subscription is disabled');

psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1')");
my ($rc, $out, $err) = psql_background_wait($waiter);
is($rc, 0, 'the wait ends without error once the subscription is enabled')
    or diag($err);
is($out, 't', 'the wait returns true after the subscription caught up');
is(scalar_query(2, "SELECT v FROM ev WHERE id = 4"), 'while_disabled',
   'the row written while the subscription was disabled has been applied');

destroy_cluster('teardown');
done_testing();
