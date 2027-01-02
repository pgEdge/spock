#!/usr/bin/env perl
#
# 114_sub_forward_origins.pl - forward_origins: cascading, exclusivity, origin advance
#
# tier: pr
#
# A subscription only receives the provider's own transactions unless its
# forward_origins is 'all', in which case the provider also relays what it
# received from its own providers.  A node may run at most one forwarding
# subscription at a time and no other enabled one next to it.  While a node
# catches up through such a cascade, a subscription to the forwarded peer
# that was created disabled has its replication origin advanced as the
# peer's transactions arrive, so that enabling it later starts at the right
# place with no duplicates and no gap (the add-node flow relies on this).
#
# On the chain n1 -> n2 -> n3 the test asserts: nothing from n1 reaches n3
# while forwarding is off, n2's own rows do; sub_alter_options turns
# forwarding on and n1's rows arrive; a second enabled subscription on n3
# is refused; a disabled subscription n3 -> n1 sees its origin advance as
# forwarded rows arrive, stand still while the n1 -> n2 leg is disabled,
# and move again after; and enabling it, once the cascade leg is disabled,
# replays nothing twice and replicates directly from n1.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster node_conninfo
                 psql_or_bail psql_fails scalar_query sub_create
                 apply_worker_pid wait_for_apply_worker_restart
                 wait_for_sub_status wait_for_row poll_query_until sync_nodes);

create_cluster(3, 'three-node cluster, DDL replication off',
               extra_conf => "spock.enable_ddl_replication = off\nspock.include_ddl_repset = off");

for my $n (1 .. 3) {
    psql_or_bail($n, "CREATE TABLE public.test_fwd (id int PRIMARY KEY, origin text); " .
                     "SELECT spock.repset_create('cascade_set'); " .
                     "SELECT spock.repset_add_table('cascade_set', 'public.test_fwd')");
}
sub_create(2, 'sub_n2_n1', 1, repsets => ['cascade_set'], sync_structure => 0, sync_data => 0);
sub_create(3, 'sub_n3_n2', 2, repsets => ['cascade_set'], sync_structure => 0, sync_data => 0);

sub n3_count {
    my ($where) = @_;
    return scalar_query(3, "SELECT count(*) FROM public.test_fwd" . ($where ? " WHERE $where" : ''));
}

note('forwarding off: only the provider\'s own rows cascade');

is(scalar_query(3, "SELECT coalesce(array_length(forward_origins, 1), 0) FROM spock.sub_show_status('sub_n3_n2')"),
   '0', 'sub_n3_n2 starts without forward origins');
psql_or_bail(1, "INSERT INTO public.test_fwd VALUES (1, 'n1 before forwarding')");
ok(wait_for_row(2, 'public.test_fwd', 'id = 1'), 'n2 received the n1 row');
ok(sync_nodes(2, 3), 'n3 caught up with n2');
is(n3_count('id = 1'), '0', 'n3 did not get the n1 row: forwarding is off');
psql_or_bail(2, "INSERT INTO public.test_fwd VALUES (2, 'n2 local')");
ok(wait_for_row(3, 'public.test_fwd', 'id = 2'), 'n3 received n2\'s own row');

note('forwarding on through sub_alter_options');

my $pid = apply_worker_pid(3, 'sub_n3_n2');
psql_or_bail(3, "SELECT spock.sub_alter_options('sub_n3_n2', '{\"forward_origins\": [\"all\"]}'::jsonb)");
is(scalar_query(3, "SELECT forward_origins FROM spock.sub_show_status('sub_n3_n2')"), '{all}',
   'sub_show_status reports forward_origins all');
$pid = wait_for_apply_worker_restart(3, 'sub_n3_n2', $pid);
like($pid, qr/^\d+$/, 'the apply worker restarted with the new setting');
psql_or_bail(1, "INSERT INTO public.test_fwd VALUES (3, 'n1 after forwarding')");
ok(sync_nodes(1, 2) && sync_nodes(2, 3), 'the chain caught up');
is(n3_count(), '2', 'n3 has the forwarded n1 row and n2\'s row, and still not the earlier n1 row');

note('one forwarding subscription excludes any other enabled one');

my $dsn1 = node_conninfo(1);
psql_fails(3, "SELECT spock.sub_create('sub_n3_n1', '$dsn1', ARRAY['cascade_set'], false, false)",
           qr/cannot enable subscription "sub_n3_n1" while subscription "sub_n3_n2" has forwarding active/,
           'an enabled subscription next to a forwarding one is refused at sub_create');
psql_or_bail(3, "SELECT spock.sub_create(subscription_name := 'sub_n3_n1', provider_dsn := '$dsn1', " .
                "replication_sets := ARRAY['cascade_set'], synchronize_structure := false, " .
                "synchronize_data := false, enabled := false)");
ok(wait_for_sub_status(3, 'sub_n3_n1', 'disabled'), 'a disabled one can be created');
psql_fails(3, "SELECT spock.sub_enable('sub_n3_n1')",
           qr/cannot enable subscription "sub_n3_n1" while subscription "sub_n3_n2" has forwarding active/,
           'enabling it while the other forwards is refused');

note('the disabled subscription\'s origin advances with forwarded rows');

my $origin = scalar_query(3, "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n3_n1'");
psql_or_bail(1, "SELECT pg_create_logical_replication_slot('$origin', 'spock_output')");
my $progress = "SELECT coalesce(pg_replication_origin_progress('$origin', false)::text, '0/0')";
is(scalar_query(3, $progress), '0/0', 'the pre-created origin starts at 0/0');

psql_or_bail(1, "INSERT INTO public.test_fwd VALUES (4, 'n1 forwarded')");
ok(wait_for_row(3, 'public.test_fwd', 'id = 4'), 'the forwarded n1 row reached n3');
ok(poll_query_until(3, "$progress <> '0/0'", 't'), 'the origin for n1 moved as the forwarded row arrived');
my $lsn_before_gap = scalar_query(3, $progress);

note('a gap in the cascade holds the origin still');

psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1')");
ok(wait_for_sub_status(2, 'sub_n2_n1', 'disabled'), 'the n1 -> n2 leg is disabled');
psql_or_bail(1, "INSERT INTO public.test_fwd VALUES (5, 'n1 during gap')");
ok(sync_nodes(2, 3), 'n3 applied everything n2 has');
is(n3_count('id = 5'), '0', 'the row written during the gap did not reach n3');
is(scalar_query(3, $progress), $lsn_before_gap, 'the origin for n1 did not move during the gap');

psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1')");
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 60), 'the n1 -> n2 leg is back');
ok(wait_for_row(3, 'public.test_fwd', 'id = 5'), 'the gap row reached n3 once the leg was back');
isnt(scalar_query(3, $progress), $lsn_before_gap, 'the origin for n1 moved again');

note('enabling the direct subscription replays nothing twice');

psql_or_bail(3, "SELECT spock.sub_disable('sub_n3_n2')");
ok(wait_for_sub_status(3, 'sub_n3_n2', 'disabled'), 'the cascade leg is disabled');
psql_or_bail(3, "SELECT spock.sub_enable('sub_n3_n1')");
ok(wait_for_sub_status(3, 'sub_n3_n1', 'replicating', 60), 'the direct subscription to n1 is replicating');
psql_or_bail(1, "INSERT INTO public.test_fwd VALUES (6, 'n1 direct')");
ok(wait_for_row(3, 'public.test_fwd', 'id = 6'), 'a new n1 row arrives directly');
is(n3_count(), '5', 'n3 has exactly the rows 2 to 6: nothing was replayed');
is(scalar_query(3, "SELECT string_agg(id::text, ',' ORDER BY id) FROM public.test_fwd"), '2,3,4,5,6',
   'and no row twice');

destroy_cluster('teardown');
done_testing();
