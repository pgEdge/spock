#!/usr/bin/env perl
#
# 705_zodan_add_node_under_load.pl - add_node joins a third node while the first two take writes
#
# tier: daily
#
# spock.add_node() copies the source while the cluster keeps running: the
# existing nodes take writes throughout the join, and the new node must end
# up with every row they wrote, whether it came through the copy or through
# the subscriptions that resume from the copy's position.  The test puts a
# non-intersecting pgbench UPDATE load on n1 and n2 (each updates its own
# accounts), joins n3 during it, stops the load and asserts that the three
# nodes hold the same pgbench_accounts.  It then removes n3, repeats the
# cycle with a load that updates the primary key column (aid = -aid), which
# both tests the identity-column update path and a second add cycle on the
# same node, and asserts the same equality.

use strict;
use warnings;
use lib 't';
use Test::More;
use IPC::Run ();
use SpockTest qw(create_cluster cross_wire destroy_cluster psql_or_bail
                 scalar_query node_port pg_bin repo_root set_guc
                 zodan_load zodan_add_node zodan_remove_node
                 sync_nodes poll_query_until wait_for_sub_status);

create_cluster(3, 'three instances: n1 and n2 a cluster, n3 blank');
cross_wire(2, ['n1', 'n2'], 'n1 and n2 replicate to each other');
zodan_load(3, blank => 1);

# Statement logging of a pgbench load would swamp the server logs.
for my $node (1 .. 3) {
    set_guc($node, 'log_statement', 'none');
    set_guc($node, 'log_min_duration_statement', -1);
    set_guc($node, 'log_min_messages', 'warning');
}
# Catch-up after the copy may replay changes whose effects are already in
# the copy; those are discarded rather than disabling the subscription.
set_guc(3, 'spock.exception_behaviour', 'transdiscard');

my $load_dir = repo_root() . '/samples/Z0DAN';
my $bin      = pg_bin();

sub accounts { scalar_query($_[0], "SELECT sum(abalance), sum(aid), count(*) FROM pgbench_accounts") }

# Start pgbench with script $file against n$node; returns the IPC::Run
# handle.
my (%pgb_out, %pgb_err);
sub start_load {
    my ($node, $file, $seconds) = @_;
    $pgb_out{$node} = '';
    $pgb_err{$node} = '';
    return IPC::Run::start(
        [ "$bin/pgbench", '-n', '-f', "$load_dir/$file", '-T', $seconds, '-j', 3, '-c', 3,
          '-p', node_port($node), '-U', 'regression', 'regression' ],
        '>', \$pgb_out{$node}, '2>', \$pgb_err{$node});
}

sub load_running {
    my ($node) = @_;
    return poll_query_until($node,
        "SELECT count(*) >= 3 FROM pg_stat_activity WHERE application_name = 'pgbench'", 't', 60);
}

sub load_alive {
    my ($handle) = @_;
    return kill(0, $handle->{KIDS}[0]{PID}) ? 1 : 0;
}

# Every direction among @nodes has applied what the others wrote so far.
sub settle {
    my (@nodes) = @_;
    for my $from (@nodes) {
        for my $to (@nodes) {
            next if $from == $to;
            ok(sync_nodes($from, $to, "n$from", 600), "n$to applied everything from n$from");
        }
    }
}

# ---------------------------------------------------------------------------
note('pgbench data replicates between n1 and n2');
# ---------------------------------------------------------------------------

system("$bin/pgbench", '-i', '-s', 1, '-p', node_port(1), '-U', 'regression', 'regression') == 0
    or BAIL_OUT('pgbench -i failed');
ok(sync_nodes(1, 2, 'n1', 300), 'n2 applied the pgbench initialisation');
is(scalar_query(2, "SELECT count(*) FROM pgbench_accounts"), '100000', 'n2 holds the 100000 accounts');

# ---------------------------------------------------------------------------
note('n3 joins during a non-intersecting update load');
# ---------------------------------------------------------------------------

my %load = (1 => start_load(1, 'n1.pgb', 600), 2 => start_load(2, 'n2.pgb', 600));
ok(load_running($_), "pgbench writes to n$_") for 1, 2;

my ($rc, $out, $err) = zodan_add_node(3, 1, verb => 0);
is($rc, 0, 'add_node n3 from n1 succeeds under load') or diag($err);
ok(load_alive($load{$_}), "the load on n$_ outlasted the join") for 1, 2;
$load{$_}->kill_kill, $load{$_}->finish for 1, 2;

ok(wait_for_sub_status(3, "sub_n${_}_n3", 'replicating', 60), "n3 replicates from n$_") for 1, 2;
settle(1, 2, 3);
is(accounts(2), accounts(1), 'n1 and n2 hold the same accounts');
is(accounts(3), accounts(1), 'n3 holds the same accounts as n1');

# ---------------------------------------------------------------------------
note('n3 leaves, and an identity-column update load runs on the pair');
# ---------------------------------------------------------------------------

($rc, $out, $err) = zodan_remove_node(3, verb => 0);
is($rc, 0, 'remove_node on n3 succeeds') or diag($err);
# n3 keeps the copied tables; a node must be blank to join again.
system("$bin/pgbench", '-i', '-I', 'd', '-p', node_port(3), '-U', 'regression', 'regression') == 0
    or BAIL_OUT('pgbench -i -I d failed on n3');
settle(1, 2);

psql_or_bail(1, "CREATE UNIQUE INDEX ON pgbench_accounts (abs(aid))");
ok(sync_nodes(1, 2, 'n1', 300), 'the index reached n2');

%load = (1 => start_load(1, 'n1_1.pgb', 15), 2 => start_load(2, 'n2_1.pgb', 15));
ok(load_running($_), "the identity-column load writes to n$_") for 1, 2;
$load{$_}->finish for 1, 2;
settle(1, 2);
is(accounts(2), accounts(1), 'n1 and n2 hold the same accounts after primary key updates');

# ---------------------------------------------------------------------------
note('n3 joins again during the identity-column update load');
# ---------------------------------------------------------------------------

%load = (1 => start_load(1, 'n1_1.pgb', 600), 2 => start_load(2, 'n2_1.pgb', 600));
ok(load_running($_), "pgbench writes to n$_ again") for 1, 2;

($rc, $out, $err) = zodan_add_node(3, 1, verb => 0);
is($rc, 0, 'add_node n3 from n1 succeeds a second time under load') or diag($err);
ok(load_alive($load{$_}), "the load on n$_ outlasted the second join") for 1, 2;
$load{$_}->kill_kill, $load{$_}->finish for 1, 2;

ok(wait_for_sub_status(3, "sub_n${_}_n3", 'replicating', 60), "n3 replicates from n$_ again") for 1, 2;
settle(1, 2, 3);
is(accounts(2), accounts(1), 'n1 and n2 hold the same accounts after the second join');
is(accounts(3), accounts(1), 'n3 holds the same accounts as n1 after the second join');

destroy_cluster('teardown');
done_testing();

END {
    for my $h (values %load) {
        next unless ref $h;
        eval { $h->kill_kill; $h->finish };
    }
}
