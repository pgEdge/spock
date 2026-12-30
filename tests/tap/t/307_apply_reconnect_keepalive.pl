#!/usr/bin/env perl
#
# 307_apply_reconnect_keepalive.pl - forced keepalive after the apply worker reconnects
#
# tier: pr
#
# Right after spock_start_replication() the apply worker sends a status
# update with replyRequested set, which makes the publisher answer with a
# keepalive ('k') at once.  The keepalive carries the publisher's sent
# position, which the worker stores as received_lsn in spock.progress, so
# received_lsn is populated within milliseconds of a reconnect instead of
# at the publisher's next timer-driven keepalive (wal_sender_timeout / 2).
# The test sets wal_sender_timeout high on the provider, restarts the
# subscriber without its resource.dat (so shared memory starts with
# received_lsn 0/0 and nothing but a keepalive can fill it), and asserts
# received_lsn is non-zero within seconds of the subscription replicating
# again.  Only 'k' messages update received_lsn; remote_insert_lsn is
# advanced by data messages, which is why received_lsn is what is checked.

use strict;
use warnings;
use lib 't';
use Test::More;
use Time::HiRes qw(time);
use SpockTest qw(
    create_cluster destroy_cluster node_datadir
    psql_or_bail scalar_query sub_create set_guc
    stop_node start_node wait_for_sub_status wait_for_row poll_query_until
);

create_cluster(2, 'provider and subscriber cluster');

note('provider keepalive timer out of reach');

# With wal_sender_timeout at 10 minutes the timer-driven keepalive would
# take 5 minutes to arrive; any received_lsn refresh within seconds must
# come from the forced status update.
set_guc(1, 'wal_sender_timeout', '10min');
is(scalar_query(1, "SHOW wal_sender_timeout"), '10min', 'provider wal_sender_timeout is 10min');

psql_or_bail($_, "CREATE TABLE keepalive (id int PRIMARY KEY)") for 1, 2;
sub_create(2, 'sub_keepalive', 1, repsets => ['default'], sync_structure => 0, sync_data => 0);

note('received_lsn after the first commit');

psql_or_bail(1, "INSERT INTO keepalive VALUES (1)");
ok(wait_for_row(2, 'keepalive', 'id = 1'), 'row replicated');
ok(poll_query_until(2, "SELECT received_lsn <> '0/0' FROM spock.progress"),
   'received_lsn populated by the first apply');

note('received_lsn after a reconnect with empty shared memory');

# A clean stop writes resource.dat, which would reseed shared memory with
# the old received_lsn on the next start and mask a broken forced
# keepalive.  Remove it so the apply worker starts from an empty entry.
stop_node(2);
my $resource_dat = node_datadir(2) . '/spock/resource.dat';
ok(-f $resource_dat, 'resource.dat written by the clean stop');
unlink $resource_dat;
ok(! -e $resource_dat, 'resource.dat removed before the restart');
start_node(2);

ok(wait_for_sub_status(2, 'sub_keepalive', 'replicating', 30),
   'subscription replicating after the restart');

# received_lsn must go from 0/0 (the reconciled empty entry) to a real LSN
# within 5 s.  Under the forced keepalive this takes milliseconds; without
# it, wal_sender_timeout / 2 = 5 minutes.
my $start = time();
my $got = poll_query_until(2,
    "SELECT received_lsn <> '0/0' FROM spock.progress WHERE received_lsn IS NOT NULL", 't', 5);
my $elapsed = time() - $start;
ok($got, sprintf('received_lsn populated within 5 s of the reconnect (%.1f s)', $elapsed));

psql_or_bail(1, "INSERT INTO keepalive VALUES (2)");
ok(wait_for_row(2, 'keepalive', 'id = 2'), 'replication continues after the reconnect');

destroy_cluster('teardown');
done_testing();
