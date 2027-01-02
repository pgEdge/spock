#!/usr/bin/env perl
#
# 701_zodan_add_node_prerequisites.pl - add_node refuses a node that is not ready
#
# tier: pr
#
# Before it changes anything, spock.add_node() checks the new node and the
# cluster it joins (Phase 1, verify_node_prerequisites): it must run on the
# new node, the new node's DSN must name the database, the new node must
# hold no user tables, it must have every login role the source has, and
# no existing node may have a disabled subscription.  spock.health_check()
# in 'pre' mode reports the same conditions as PASS/FAIL lines without
# raising.
#
# The test drives each refusal on a blank node and asserts the error text,
# that the blank node is still not a member and that nothing was created
# for it on the source, then meets the prerequisites and asserts that the
# join succeeds.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster psql psql_or_bail scalar_query
                 node_conninfo node_port
                 zodan_load zodan_add_node wait_for_sub_status);

create_cluster(3, 'three instances: n1 a single-node cluster, n2 and n3 blank');
zodan_load(1);
zodan_load(2, blank => 1);
zodan_load(3, blank => 1);

psql_or_bail(1, q{
    CREATE TABLE public.t_pre (id int PRIMARY KEY, v text);
    INSERT INTO public.t_pre VALUES (1, 'one');
});

sub members { scalar_query($_[0], "SELECT string_agg(node_name, ',' ORDER BY node_name) FROM spock.node") }

# What a refused join must leave behind: nothing.
sub still_blank {
    my ($node, $what) = @_;
    is(scalar_query($node, "SELECT count(*) FROM spock.local_node"), '0', "n$node is not a member after $what");
    is(scalar_query($node, "SELECT count(*) FROM spock.subscription"), '0', "n$node has no subscription after $what");
    is(scalar_query(1, "SELECT count(*) FROM spock.node WHERE node_name = 'n$node'"), '0',
       "n1 did not register n$node after $what");
    is(scalar_query(1, "SELECT count(*) FROM pg_replication_slots WHERE slot_name LIKE '%\\_n$node'"), '0',
       "n1 holds no slot for n$node after $what");
}

# ---------------------------------------------------------------------------
note('add_node must run on the new node');
# ---------------------------------------------------------------------------

my ($rc, $out, $err) = psql(1, "CALL spock.add_node('n1', '" . node_conninfo(1)
    . "', 'n2', '" . node_conninfo(2) . "')");
isnt($rc, 0, 'add_node run on the source is refused');
like($err, qr/must be run on the new node being added/, 'the error says to run it on the new node');
still_blank(2, 'the call on the source');

# ---------------------------------------------------------------------------
note('the DSN of the new node must name the database');
# ---------------------------------------------------------------------------

(my $dsn_no_db = node_conninfo(2)) =~ s/dbname=\S+\s*//;
($rc, $out, $err) = zodan_add_node(2, 1, new_dsn => $dsn_no_db);
isnt($rc, 0, 'add_node with a new node DSN lacking dbname is refused');
like($err, qr/Database name must be explicitly included/, 'the error names the missing dbname');
still_blank(2, 'the DSN without dbname');

# ---------------------------------------------------------------------------
note('the new node must hold no user tables');
# ---------------------------------------------------------------------------

psql_or_bail(2, "CREATE TABLE public.leftover (id int PRIMARY KEY)");
($rc, $out, $err) = psql(2, "CALL spock.health_check('n1', '" . node_conninfo(1)
    . "', 'n2', '" . node_conninfo(2) . "', 'pre')");
isnt($rc, 0, 'health_check pre fails on a node with a user table');
like($err, qr/FAIL: New node database has 1 user-created tables/, 'health_check pre reports the user table');
like($err, qr/Checks Failed: 1/, 'health_check pre counts that one failure');
like($err, qr/RESULT: FAILED/, 'health_check pre ends with a failed result');

($rc, $out, $err) = zodan_add_node(2, 1);
isnt($rc, 0, 'add_node is refused while the new node has a user table');
like($err, qr/has user-created tables/, 'the error names the user tables');
still_blank(2, 'the user table');
psql_or_bail(2, "DROP TABLE public.leftover");

# ---------------------------------------------------------------------------
note('the new node must have every login role of the source');
# ---------------------------------------------------------------------------

psql_or_bail(1, "CREATE ROLE app_login LOGIN");
($rc, $out, $err) = zodan_add_node(2, 1);
isnt($rc, 0, 'add_node is refused while a login role of the source is missing');
like($err, qr/missing the following users that exist on source node: app_login/,
     'the error names the missing role');
still_blank(2, 'the missing role');
psql_or_bail($_, "CREATE ROLE app_login LOGIN") for 2, 3;

# ---------------------------------------------------------------------------
note('a node that meets the prerequisites joins');
# ---------------------------------------------------------------------------

($rc, $out, $err) = zodan_add_node(2, 1);
is($rc, 0, 'add_node n2 from n1 succeeds once the prerequisites are met') or diag($err);
is(members(2), 'n1,n2', 'n2 is a member');
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 60), 'n2 replicates from n1');
ok(wait_for_sub_status(1, 'sub_n2_n1', 'replicating', 60), 'n1 replicates from n2');
is(scalar_query(2, "SELECT count(*) FROM public.t_pre"), '1', 'the data was copied to n2');

# ---------------------------------------------------------------------------
note('no existing node may have a disabled subscription');
# ---------------------------------------------------------------------------

# The check visits every member other than the source, so the disabled
# subscription is on n2.
psql_or_bail(2, "SELECT spock.sub_disable('sub_n1_n2')");
($rc, $out, $err) = zodan_add_node(3, 1);
isnt($rc, 0, 'add_node is refused while n2 has a disabled subscription');
like($err, qr/Node n2 has disabled subscription sub_n1_n2/, 'the error names the disabled subscription');
still_blank(3, 'the disabled subscription');
is(scalar_query(2, "SELECT count(*) FROM pg_replication_slots WHERE slot_name LIKE '%\\_n3'"), '0',
   'n2 holds no slot for n3 either');

psql_or_bail(2, "SELECT spock.sub_enable('sub_n1_n2')");
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 60), 'the subscription on n2 replicates again');
($rc, $out, $err) = zodan_add_node(3, 1);
is($rc, 0, 'add_node n3 from n1 succeeds once every subscription is enabled') or diag($err);
is(members($_), 'n1,n2,n3', "n$_ sees all three members") for 1 .. 3;
ok(wait_for_sub_status(3, "sub_n${_}_n3", 'replicating', 60), "n3 replicates from n$_") for 1, 2;

destroy_cluster('teardown');
done_testing();
