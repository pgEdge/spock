#!/usr/bin/env perl
#
# 112_sub_enable_disable.pl - sub_disable(), sub_enable() and the provider slot
#
# tier: pr
#
# sub_disable() stops the apply worker and keeps the subscription's slot and
# origin, so that sub_enable() resumes where it left off without losing the
# rows written in between.  A subscription created with enabled := false
# takes no sync and gets no slot: the add-node procedure creates the slot
# before enabling.  sub_enable() on such a subscription checks that the
# provider has a usable slot and refuses, with the way to create it, rather
# than starting a worker that fails every few seconds on the missing slot.
#
# The test first disables and re-enables an ordinary subscription (status,
# worker, slot activity, no lost rows, the immediate flag inside a
# transaction), then drives the disabled-created case: enable refused
# without a slot and with a slot of the wrong plugin, enable going through
# once the slot exists, a slot made by hand before the first enable, and a
# slot lost after the origin has moved, which is left for the worker.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster node_conninfo
                 psql psql_or_bail psql_fails scalar_query sub_create sub_drop
                 wait_for_sub_status wait_for_row poll_query_until);

create_cluster(3, 'three-node cluster');

my $dsn1 = node_conninfo(1);
psql_or_bail($_, "CREATE TABLE public.t112 (id int PRIMARY KEY, v text)") for 1 .. 3;

sub slot_name   { scalar_query($_[0], "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = '$_[1]'") }
sub slot_count  { scalar_query($_[0], "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$_[1]'") }
sub sub_enabled { scalar_query($_[0], "SELECT sub_enabled FROM spock.subscription WHERE sub_name = '$_[1]'") }
sub workers     { scalar_query($_[0], "SELECT count(*) FROM pg_stat_activity WHERE application_name LIKE 'spock apply %'") }

sub create_disabled_sub {
    my ($node, $name) = @_;
    psql_or_bail($node,
        "SELECT spock.sub_create(subscription_name := '$name', provider_dsn := '$dsn1', " .
        "replication_sets := ARRAY['default', 'default_insert_only', 'ddl_sql'], " .
        "synchronize_structure := false, synchronize_data := false, enabled := false)");
}

note('disable and enable an ordinary subscription');

sub_create(2, 'sub_n2_n1', 1, sync_structure => 0, sync_data => 0);
my $slot = slot_name(2, 'sub_n2_n1');
psql_or_bail(1, "INSERT INTO public.t112 VALUES (1, 'before disable')");
ok(wait_for_row(2, 'public.t112', 'id = 1'), 'a row replicates while enabled');

is(scalar_query(2, "SELECT spock.sub_disable('sub_n2_n1')"), 't', 'sub_disable returns true');
is(sub_enabled(2, 'sub_n2_n1'), 'f', 'the subscription is marked disabled');
ok(wait_for_sub_status(2, 'sub_n2_n1', 'disabled'), 'sub_show_status reports disabled');
ok(poll_query_until(2, "SELECT count(*) FROM pg_stat_activity WHERE application_name LIKE 'spock apply %'", '0'),
   'the apply worker exited');
ok(poll_query_until(1, "SELECT active FROM pg_replication_slots WHERE slot_name = '$slot'", 'f'),
   'the slot stays on the provider, inactive');
is(scalar_query(2, "SELECT count(*) FROM pg_replication_origin WHERE roname = '$slot'"), '1',
   'the origin stays on the subscriber');

psql_or_bail(1, "INSERT INTO public.t112 VALUES (2, 'while disabled')");
is(scalar_query(2, "SELECT spock.sub_disable('sub_n2_n1')"), 't', 'disabling twice is harmless');

psql_fails(2, "BEGIN; SELECT spock.sub_enable('sub_n2_n1', true); COMMIT",
           qr/immediate = true cannot be run inside a transaction block/,
           'sub_enable with immediate inside a transaction block is refused');
is(sub_enabled(2, 'sub_n2_n1'), 'f', 'the refused enable changed nothing');

is(scalar_query(2, "SELECT spock.sub_enable('sub_n2_n1')"), 't', 'sub_enable returns true');
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 60), 'the subscription replicates again');
ok(wait_for_row(2, 'public.t112', 'id = 2'), 'the row written while disabled arrives');
ok(poll_query_until(1, "SELECT active FROM pg_replication_slots WHERE slot_name = '$slot'", 't'),
   'the slot is active again');
is(scalar_query(2, "SELECT spock.sub_enable('sub_n2_n1')"), 't', 'enabling twice is harmless');

psql_fails(2, "BEGIN; SELECT spock.sub_disable('sub_n2_n1', true); COMMIT",
           qr/immediate = true cannot be run inside a transaction block/,
           'sub_disable with immediate inside a transaction block is refused');
is(sub_enabled(2, 'sub_n2_n1'), 't', 'the refused disable changed nothing');

psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1', true)");
ok(poll_query_until(2, "SELECT count(*) FROM pg_stat_activity WHERE application_name LIKE 'spock apply %'", '0'),
   'sub_disable with immediate kills the apply worker');
sub_drop(2, 'sub_n2_n1');

note('a subscription created disabled: enable refused without a slot');

create_disabled_sub(2, 'sub_n2_n1');
my $slot2 = slot_name(2, 'sub_n2_n1');
is(slot_count(1, $slot2), '0', 'no slot on the provider while the subscription is disabled');
is(scalar_query(2, "SELECT count(*) FROM pg_replication_origin WHERE roname = '$slot2'"), '1',
   'the origin was created at sub_create');

my ($rc, $out, $err) = psql(2, "SELECT spock.sub_enable('sub_n2_n1', true)");
isnt($rc, 0, 'sub_enable fails when the provider has no slot');
like($err, qr/ERROR:.*replication slot "\Q$slot2\E" does not exist on provider "n1"/,
     'the error names the missing slot and the provider');
like($err, qr/HINT:.*pg_create_logical_replication_slot\('\Q$slot2\E', 'spock_output'\)/,
     'the hint gives the way to create the slot');
is(slot_count(1, $slot2), '0', 'sub_enable created no slot');
is(sub_enabled(2, 'sub_n2_n1'), 'f', 'the subscription stays disabled');

psql_or_bail(1, "SELECT pg_create_logical_replication_slot('$slot2', 'test_decoding')");
psql_fails(2, "SELECT spock.sub_enable('sub_n2_n1', true)",
           qr/replication slot "\Q$slot2\E" on provider "n1" cannot be used/,
           'sub_enable fails when the slot has the wrong plugin');
is(sub_enabled(2, 'sub_n2_n1'), 'f', 'the subscription still stays disabled');
psql_or_bail(1, "SELECT pg_drop_replication_slot('$slot2')");

note('enable goes through once the slot exists');

psql_or_bail(1, "SELECT pg_create_logical_replication_slot('$slot2', 'spock_output')");
psql_or_bail(1, "INSERT INTO public.t112 VALUES (3, 'after slot, before enable')");
psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1', true)");
is(sub_enabled(2, 'sub_n2_n1'), 't', 'sub_enable goes through once the slot exists');
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 60), 'the n2 subscription is replicating');
ok(wait_for_row(2, 'public.t112', 'id = 3'),
   'the row written between slot creation and enable reaches n2');

note('a slot made by hand before the first enable, as add-node does');

create_disabled_sub(3, 'sub_n3_n1');
my $slot3 = slot_name(3, 'sub_n3_n1');
psql_or_bail(1, "SELECT pg_create_logical_replication_slot('$slot3', 'spock_output')");
psql_or_bail(1, "INSERT INTO public.t112 VALUES (4, 'after slot, before enable')");
psql_or_bail(3, "SELECT spock.sub_enable('sub_n3_n1', true)");
ok(wait_for_sub_status(3, 'sub_n3_n1', 'replicating', 60), 'the n3 subscription is replicating');
ok(wait_for_row(3, 'public.t112', 'id = 4'),
   'the row written between slot creation and enable reaches n3');

note('a slot lost after the origin has moved is left for the worker');

ok(poll_query_until(2, "SELECT pg_replication_origin_progress('$slot2', false) > '0/0'", 't'),
   'the n2 origin has moved');
psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1', true)");
ok(poll_query_until(1, "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$slot2' AND NOT active", '1'),
   'the n2 subscription let go of its slot');
psql_or_bail(1, "SELECT pg_drop_replication_slot('$slot2')");

psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1', true)");
is(sub_enabled(2, 'sub_n2_n1'), 't', 'sub_enable goes through once the origin has moved');
is(slot_count(1, $slot2), '0', 'sub_enable made no slot');
ok(wait_for_sub_status(2, 'sub_n2_n1', 'down', 60),
   'the worker reports the lost slot: the subscription is down');
psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1', true)");

destroy_cluster('teardown');
done_testing();
