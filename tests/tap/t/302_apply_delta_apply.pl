#!/usr/bin/env perl
#
# 302_apply_delta_apply.pl - delta apply columns (log_old_value + spock.delta_apply)
#
# tier: pr
#
# A column with the attribute options log_old_value=true and
# delta_apply_function=spock.delta_apply is a conflict-free counter: the
# provider logs the old value of the column with every UPDATE and the apply
# worker stores local + (new - old) instead of the new value, whichever side
# of a conflict wins.  The test cross-wires two nodes, updates the same row
# on both while they are cut off from each other, and asserts both converge
# on the sum of the two deltas (a plain last-update-wins apply would keep
# one of them).  It also asserts the documented safety valve: with
# log_old_value turned off on the provider the plain new value is applied.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(
    create_cluster cross_wire destroy_cluster
    psql_or_bail scalar_query sync_nodes wait_for_sub_status
);

create_cluster(2, 'two-node cluster');
cross_wire(2, undef, 'nodes subscribed to each other');

note('the delta_apply function');

is(scalar_query(1, "SELECT spock.delta_apply(10, 15, 100)"), '105',
   'delta_apply(old, new, local) returns local + (new - old) for int4');
is(scalar_query(1, "SELECT spock.delta_apply(10.5::numeric, 10.0::numeric, 2.25::numeric)"), '1.75',
   'delta_apply handles a negative numeric delta');
is(scalar_query(1, "SELECT spock.delta_apply(1::int8, 3::int8, 9223372036854775800::int8)"),
   '9223372036854775802', 'delta_apply works on int8');

note('delta apply columns on a replicated table');

psql_or_bail(1, "CREATE TABLE acct (id int PRIMARY KEY, bal int NOT NULL, amount numeric NOT NULL)");
ok(sync_nodes(1, 2), 'table definition replicated to n2');

# The attribute options are set on each node directly: they must be the
# same on both sides for the delta to be logged and applied either way.
for my $n (1, 2) {
    psql_or_bail($n, q{
        SET spock.enable_ddl_replication = off;
        ALTER TABLE acct ALTER COLUMN bal
            SET (log_old_value = true, delta_apply_function = spock.delta_apply);
        ALTER TABLE acct ALTER COLUMN amount
            SET (log_old_value = true, delta_apply_function = spock.delta_apply);
    });
}
# Some PostgreSQL builds add attribute options of their own, so match
# the two spock sets rather than the whole array.
my $attopts = scalar_query(2, "SELECT attoptions::text FROM pg_attribute WHERE attrelid = 'acct'::regclass AND attname = 'bal'");
like($attopts, qr/(^|[{,])log_old_value=true([,}]|$)/, 'log_old_value is stored on the subscriber side');
like($attopts, qr/(^|[{,])delta_apply_function=spock\.delta_apply([,}]|$)/,
     'delta_apply_function is stored on the subscriber side');

psql_or_bail(1, "INSERT INTO acct VALUES (1, 100, 100.00)");
ok(sync_nodes(1, 2), 'seed row replicated');
is(scalar_query(2, "SELECT bal || '/' || amount FROM acct WHERE id = 1"), '100/100.00',
   'seed row has the same values on n2');

psql_or_bail(1, "UPDATE acct SET bal = bal + 10, amount = amount + 0.25 WHERE id = 1");
ok(sync_nodes(1, 2), 'a plain update replicated');
is(scalar_query(2, "SELECT bal || '/' || amount FROM acct WHERE id = 1"), '110/100.25',
   'a delta applied on a converged row gives the new value');

psql_or_bail(2, "UPDATE acct SET bal = bal - 5, amount = amount - 0.05 WHERE id = 1");
ok(sync_nodes(2, 1), 'an update from the other direction replicated');
is(scalar_query(1, "SELECT bal || '/' || amount FROM acct WHERE id = 1"), '105/100.20',
   'the delta is applied in both directions');

note('concurrent updates on both nodes converge on the sum of the deltas');

# Cut the nodes off from each other so that both updates are local when
# they commit; once the subscriptions come back each node applies the
# other's update against its own already-changed value.
psql_or_bail(1, "SELECT spock.sub_disable('sub_n1_n2', true)");
psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1', true)");
ok(wait_for_sub_status(1, 'sub_n1_n2', 'disabled', 30), 'n1 stopped receiving from n2');
ok(wait_for_sub_status(2, 'sub_n2_n1', 'disabled', 30), 'n2 stopped receiving from n1');

psql_or_bail(1, "UPDATE acct SET bal = bal + 10, amount = amount + 1.00 WHERE id = 1");
psql_or_bail(2, "UPDATE acct SET bal = bal + 5, amount = amount + 0.50 WHERE id = 1");
is(scalar_query(1, "SELECT bal || '/' || amount FROM acct WHERE id = 1"), '115/101.20',
   'n1 holds its own update only');
is(scalar_query(2, "SELECT bal || '/' || amount FROM acct WHERE id = 1"), '110/100.70',
   'n2 holds its own update only');

psql_or_bail(1, "SELECT spock.sub_enable('sub_n1_n2', true)");
psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1', true)");
ok(wait_for_sub_status(1, 'sub_n1_n2', 'replicating', 60), 'n1 receives from n2 again');
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 60), 'n2 receives from n1 again');
ok(sync_nodes(1, 2), 'n2 applied the update from n1');
ok(sync_nodes(2, 1), 'n1 applied the update from n2');

is(scalar_query(1, "SELECT bal || '/' || amount FROM acct WHERE id = 1"), '120/101.70',
   'n1 converged on the sum of both deltas');
is(scalar_query(2, "SELECT bal || '/' || amount FROM acct WHERE id = 1"), '120/101.70',
   'n2 converged on the sum of both deltas');

# n2's local update is the newer one, so last-update-wins would have kept
# it when n1's update arrived; the delta override is counted as a DCA.
is(scalar_query(2, "SELECT n_dca FROM spock.subscription_stats WHERE subscription_name = 'sub_n2_n1'"),
   '1', 'the delta override of a lost conflict is counted in n_dca on n2');
is(scalar_query(1, "SELECT n_dca FROM spock.subscription_stats WHERE subscription_name = 'sub_n1_n2'"),
   '0', 'the winning side needed no override');

note('log_old_value off on the provider applies the plain new value');

psql_or_bail(1, "SELECT spock.sub_disable('sub_n1_n2', true)");
ok(wait_for_sub_status(1, 'sub_n1_n2', 'disabled', 30), 'n1 cut off from n2');
psql_or_bail(2, "UPDATE acct SET bal = 50 WHERE id = 1");
is(scalar_query(2, "SELECT bal FROM acct WHERE id = 1"), '50', 'n2 diverged locally');

psql_or_bail(1, q{
    SET spock.enable_ddl_replication = off;
    ALTER TABLE acct ALTER COLUMN bal SET (log_old_value = false);
});
psql_or_bail(1, "UPDATE acct SET bal = 1000 WHERE id = 1");
ok(sync_nodes(1, 2), 'the update without an old value replicated');
is(scalar_query(2, "SELECT bal FROM acct WHERE id = 1"), '1000',
   'without an old value the plain new value replaces the diverged local value');

psql_or_bail(1, "SELECT spock.sub_enable('sub_n1_n2', true)");
ok(wait_for_sub_status(1, 'sub_n1_n2', 'replicating', 60), 'n1 receives from n2 again');
ok(sync_nodes(2, 1), 'n1 applied the update n2 made while cut off');
is(scalar_query(1, "SELECT bal FROM acct WHERE id = 1"), '930',
   'n1 applied the older delta (50 - 120) on top of its newer local value');

destroy_cluster('teardown');
done_testing();
