#!/usr/bin/env perl
#
# 111_sub_drop_slot_cleanup.pl - sub_drop() and what it cleans up, slot naming
#
# tier: pr
#
# The slot a subscription uses on its provider and the replication origin it
# uses locally are both named by spock_gen_slot_name(); sub_drop() stops the
# apply worker, drops the slot on the provider, the origin, the sync status
# rows and, when it was the last subscription to that provider, the cached
# provider node row.  The test asserts the slot name format first, then a
# plain sub_drop and everything it removes, then a sub_drop while the
# provider is down: the subscription still goes, the slot is reported as
# left behind, and node_drop() on the provider later removes it.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster node_conninfo
                 psql psql_or_bail psql_fails scalar_query sub_create
                 apply_worker_pid poll_query_until stop_node start_node);

create_cluster(2, 'two-node cluster');

note('spock_gen_slot_name');

my $gen = "SELECT spock.spock_gen_slot_name('regression', 'n1', 'sub_n2_n1')";
is(scalar_query(2, $gen), 'spk_regression_n1_sub_n2_n1',
   'short names give spk_<database>_<provider>_<subscription>');
is(scalar_query(2, "SELECT spock.spock_gen_slot_name('Regression', 'Node-1', 'Sub.X')"),
   'spk__egression__ode_1__ub__', 'characters outside [a-z0-9_] become underscores');
my $long = 'a' x 40;
my $long_slot = scalar_query(2, "SELECT spock.spock_gen_slot_name('$long', '$long', '$long')");
cmp_ok(length($long_slot), '<=', 63, 'long names are shortened to fit a slot name');
like($long_slot, qr/^spk_a+[0-9a-f]+_a+[0-9a-f]+_a+[0-9a-f]+$/,
     'each long component is cut and suffixed with a hash');

note('sub_drop');

psql_or_bail(1, "CREATE TABLE public.drop_tbl (id int PRIMARY KEY)");
sub_create(2, 'sub_n2_n1', 1, sync_structure => 0, sync_data => 0);
my $slot = scalar_query(2, "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n2_n1'");
is($slot, scalar_query(2, $gen), 'the subscription slot is named by spock_gen_slot_name');
ok(poll_query_until(1, "SELECT active FROM pg_replication_slots WHERE slot_name = '$slot'", 't'),
   'the slot is active on the provider');
is(scalar_query(2, "SELECT count(*) FROM pg_replication_origin WHERE roname = '$slot'"), '1',
   'the origin exists on the subscriber');
like(apply_worker_pid(2, 'sub_n2_n1'), qr/^\d+$/, 'the apply worker is running');

psql_fails(2, "SELECT spock.sub_drop('nope')", qr/subscriber nope not found/,
           'dropping an unknown subscription is an error');
is(scalar_query(2, "SELECT spock.sub_drop('nope', true)"), '0',
   'sub_drop with ifexists returns 0 for an unknown subscription');

is(scalar_query(2, "SELECT spock.sub_drop('sub_n2_n1')"), '1', 'sub_drop returns 1');
is(scalar_query(2, "SELECT count(*) FROM spock.subscription"), '0', 'the subscription row is gone');
is(scalar_query(2, "SELECT count(*) FROM spock.local_sync_status"), '0', 'its sync status rows are gone');
is(scalar_query(2, "SELECT count(*) FROM pg_replication_origin WHERE roname = '$slot'"), '0',
   'the origin is gone');
ok(poll_query_until(2, "SELECT count(*) FROM pg_stat_activity WHERE application_name LIKE 'spock apply %'", '0'),
   'the apply worker is gone');
ok(poll_query_until(1, "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$slot'", '0'),
   'the slot is gone from the provider');
is(scalar_query(2, "SELECT count(*) FROM spock.node WHERE node_name = 'n1'"), '0',
   'the cached provider node row went with the last subscription');

note('sub_drop while the provider is down');

sub_create(2, 'sub_n2_n1', 1, sync_structure => 0, sync_data => 0);
ok(poll_query_until(1, "SELECT active FROM pg_replication_slots WHERE slot_name = '$slot'", 't'),
   'the slot is active again');
stop_node(1);
my ($rc, $out, $err) = psql(2, "SELECT spock.sub_drop('sub_n2_n1')");
is($rc, 0, 'sub_drop succeeds with the provider down');
like($err, qr/could not drop slot "$slot" on provider, you will probably have to drop it manually/,
     'it warns that the slot was left on the provider');
is(scalar_query(2, "SELECT count(*) FROM spock.subscription"), '0', 'the subscription row is gone');
is(scalar_query(2, "SELECT count(*) FROM pg_replication_origin WHERE roname = '$slot'"), '0',
   'the origin is gone');

start_node(1);
is(scalar_query(1, "SELECT active FROM pg_replication_slots WHERE slot_name = '$slot'"), 'f',
   'the slot survived on the provider, inactive');
is(scalar_query(1, "SELECT spock.node_drop('n1')"), 't', 'node_drop on the provider succeeds');
is(scalar_query(1, "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$slot'"), '0',
   'node_drop removed the leftover slot');
psql_or_bail(1, "SELECT spock.node_create('n1', '" . node_conninfo(1) . "')");

destroy_cluster('teardown');
done_testing();
