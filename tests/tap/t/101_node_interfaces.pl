#!/usr/bin/env perl
#
# 101_node_interfaces.pl - node interfaces and switching a subscription between them
#
# tier: pr
#
# A node can be reached through more than one interface (dsn): node_create()
# and sub_create() make the default one, node_add_interface() adds more,
# sub_alter_interface() moves a subscription to another one and
# node_drop_interface() removes one that nothing uses.  The test runs a
# subscriber against a provider, adds a second interface to the provider's
# row on the subscriber, switches the subscription to it and back, and
# asserts the catalog rows, the apply worker restart that a switch causes,
# that rows still replicate afterwards, that a switch rolled back with its
# transaction restarts nothing, that an interface nobody can connect to
# takes the subscription down until it is switched back, and the refusals
# (duplicate name, unknown node or interface, interface still in use).

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster node_conninfo node_port
                 psql_or_bail psql_fails scalar_query sub_create
                 apply_worker_pid wait_for_apply_worker_restart
                 wait_for_sub_status wait_for_row log_offset wait_for_log
                 poll_query_until sync_nodes);

create_cluster(2, 'two-node cluster');

my $dsn1 = node_conninfo(1);
(my $dsn1_packed = $dsn1) =~ s/\s+//g;
# The alternate interface connects as another role, which is what shows
# on the provider that the new dsn is in use.
(my $alt_dsn = $dsn1) =~ s/user=regression/user=super/;
(my $alt_dsn_packed = $alt_dsn) =~ s/\s+//g;

# DDL replication is on, so the table reaches n2 and joins 'default' by itself.
psql_or_bail(1, "CREATE TABLE public.ifc (id int PRIMARY KEY, v text)");
sub_create(2, 'sub_n2_n1', 1);
ok(sync_nodes(1, 2), 'the table definition replicated to the subscriber');

sub current_if {
    return scalar_query(2,
        "SELECT i.if_name FROM spock.subscription s JOIN spock.node_interface i " .
        "ON i.if_id = s.sub_origin_if WHERE s.sub_name = 'sub_n2_n1'");
}

note('node_add_interface');

my $if_id = scalar_query(2, "SELECT spock.node_add_interface('n1', 'n1_alt', '$alt_dsn')");
like($if_id, qr/^\d+$/, 'node_add_interface returns the interface id');
is(scalar_query(2, "SELECT if_name || '|' || if_dsn FROM spock.node_interface " .
                   "WHERE if_id = $if_id AND if_nodeid = (SELECT node_id FROM spock.node " .
                   "WHERE node_name = 'n1')"),
   "n1_alt|$alt_dsn_packed", 'the interface row carries the name and dsn under node n1');
is(current_if(), 'n1', 'the subscription still uses the default interface');

psql_fails(2, "SELECT spock.node_add_interface('n1', 'n1_alt', '$alt_dsn')",
           qr/already has interface named "n1_alt"/,
           'adding an interface name twice to the same node is refused');
psql_fails(2, "SELECT spock.node_add_interface('nope', 'x', '$alt_dsn')",
           qr/node nope not found/,
           'adding an interface to an unknown node is refused');

note('sub_alter_interface');

my $pid_before = apply_worker_pid(2, 'sub_n2_n1');
like($pid_before, qr/^\d+$/, 'the apply worker is running before the switch');

is(scalar_query(2, "SELECT spock.sub_alter_interface('sub_n2_n1', 'n1_alt')"), 't',
   'sub_alter_interface returns true when the interface changes');
is(current_if(), 'n1_alt', 'the subscription now points at the new interface');
is(scalar_query(2, "SELECT provider_dsn FROM spock.sub_show_status('sub_n2_n1')"),
   $alt_dsn_packed, 'sub_show_status reports the new provider dsn');

my $pid_after = wait_for_apply_worker_restart(2, 'sub_n2_n1', $pid_before);
like($pid_after, qr/^\d+$/, 'the apply worker restarted and is replicating again');
isnt($pid_after, $pid_before, 'the new worker is a different process');
ok(poll_query_until(1, "SELECT count(*) FROM pg_stat_replication WHERE usename = 'super'", '1'),
   'the walsender connection was made through the new dsn');

psql_or_bail(1, "INSERT INTO public.ifc VALUES (1, 'after switch')");
ok(wait_for_row(2, 'public.ifc', "id = 1"),
   'a row inserted after the switch replicates through the new interface');

is(scalar_query(2, "SELECT spock.sub_alter_interface('sub_n2_n1', 'n1_alt')"), 'f',
   'switching to the interface already in use returns false');
is(apply_worker_pid(2, 'sub_n2_n1'), $pid_after,
   'a no-op switch does not restart the apply worker');
psql_fails(2, "SELECT spock.sub_alter_interface('sub_n2_n1', 'nope')",
           qr/node interface "nope" not found/,
           'switching to an unknown interface is refused');

note('a switch rolled back with its transaction');

psql_or_bail(2, "BEGIN; SELECT spock.sub_alter_interface('sub_n2_n1', 'n1'); ROLLBACK;");
is(current_if(), 'n1_alt', 'the rolled-back switch left the interface unchanged');
psql_or_bail(1, "INSERT INTO public.ifc VALUES (2, 'after rollback')");
ok(wait_for_row(2, 'public.ifc', "id = 2"), 'replication continues after the rollback');
is(apply_worker_pid(2, 'sub_n2_n1'), $pid_after,
   'the rolled-back switch did not restart the apply worker');

note('node_drop_interface');

psql_fails(2, "SELECT spock.node_drop_interface('n1', 'n1_alt')",
           qr/cannot drop interface "n1_alt" for node "n1" because subscription "sub_n2_n1" is using it/,
           'an interface a subscription uses cannot be dropped');
psql_fails(2, "SELECT spock.node_drop_interface('n1', 'nope')",
           qr/interface "nope" for node "n1" not found/,
           'dropping an unknown interface is refused');

is(scalar_query(2, "SELECT spock.sub_alter_interface('sub_n2_n1', 'n1')"), 't',
   'the subscription switches back to the default interface');
$pid_before = $pid_after;
$pid_after = wait_for_apply_worker_restart(2, 'sub_n2_n1', $pid_before);
like($pid_after, qr/^\d+$/, 'the apply worker restarted on the default interface');
is(scalar_query(2, "SELECT spock.node_drop_interface('n1', 'n1_alt')"), 't',
   'node_drop_interface returns true once the interface is unused');
is(scalar_query(2, "SELECT count(*) FROM spock.node_interface WHERE if_id = $if_id"),
   '0', 'the interface row is gone');

note('an interface nobody answers on');

my $dead_port = node_port(2) + 10;
psql_or_bail(2, "SELECT spock.node_add_interface('n1', 'n1_dead', " .
                "'host=127.0.0.1 port=$dead_port dbname=regression user=regression')");
my $off = log_offset(2);
psql_or_bail(2, "SELECT spock.sub_alter_interface('sub_n2_n1', 'n1_dead')");
ok(wait_for_log(2, qr/could not connect to the provider|could not connect to server|Connection refused/i, $off, 60),
   'the apply worker reports that it cannot connect through the dead interface');
ok(!wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 5),
   'the subscription is not replicating while on the dead interface');
psql_or_bail(1, "INSERT INTO public.ifc VALUES (3, 'while dead')");

psql_or_bail(2, "SELECT spock.sub_alter_interface('sub_n2_n1', 'n1')");
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 60),
   'switching back to a working interface brings the subscription up');
ok(wait_for_row(2, 'public.ifc', "id = 3"),
   'the row written while the interface was dead arrives after the switch back');
is(scalar_query(2, "SELECT spock.node_drop_interface('n1', 'n1_dead')"), 't',
   'the dead interface can be dropped once unused');

destroy_cluster('teardown');
done_testing();
