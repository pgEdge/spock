#!/usr/bin/perl
# Two Spock nodes that name each other's subscription in
# synchronous_standby_names.
#
# The apply worker holds its feedback to the publisher until the subscriber's
# synchronous standby has flushed the local commit.  The hold protects a
# failover to a physical standby.  A subscriber of another node is not one,
# and waiting on it deadlocks: each node's synchronous position depends on the
# feedback of the other node's apply worker, which waits in turn.  Every
# commit on both nodes then waits in SyncRepWaitForLSN().
#
# Neither node has a physical standby here, so no hold may be queued, and
# commits on both nodes must return after the apply workers restart.
#
# Each write runs in the background and the test polls for it, so that a
# commit that waits for ever fails a check instead of hanging the test.
#
# Copyright (c) 2022-2026, pgEdge, Inc.

use strict;
use warnings;
use Test::More;
use lib '.';
use SpockTest qw(create_cluster cross_wire destroy_cluster
                 scalar_query psql_or_bail get_test_config poll_query_until);

create_cluster(2, 'Create 2-node cluster');

my $config     = get_test_config();
my $node_ports = $config->{node_ports};
my $dbname     = $config->{db_name};
my $pg_bin     = $config->{pg_bin};

my $sync_names_set = 0;

# Do not leave either node waiting for a synchronous standby while the
# cluster is taken down.
END
{
    local $?;
    if ($sync_names_set)
    {
        for my $port (@$node_ports)
        {
            system("$pg_bin/psql -X -q -p $port -d $dbname "
                 . "-c \"ALTER SYSTEM RESET synchronous_standby_names\" "
                 . "-c \"SELECT pg_reload_conf()\" >/dev/null 2>&1");
        }
    }
}

cross_wire(2, ['n1', 'n2'], 'Subscribe n1 to n2 and n2 to n1');

# Create the table on both nodes without replicating the DDL, and put it in
# the default replication set of both.
for my $node (1, 2)
{
    psql_or_bail($node, "SET spock.enable_ddl_replication = off; "
                      . "CREATE TABLE mut_t (id int PRIMARY KEY, src int)");
    psql_or_bail($node, "SELECT spock.repset_add_table('default', 'mut_t')");
}

# The apply worker connects with its slot name as application_name.  The
# subscription n1 holds is served by a walsender of n2, and the reverse.
my $slot_on_n1 = scalar_query(1, "SELECT sub_slot_name FROM spock.subscription");
my $slot_on_n2 = scalar_query(2, "SELECT sub_slot_name FROM spock.subscription");

$sync_names_set = 1;
psql_or_bail(1, "ALTER SYSTEM SET synchronous_standby_names = '$slot_on_n2'");
psql_or_bail(1, "SELECT pg_reload_conf()");
psql_or_bail(2, "ALTER SYSTEM SET synchronous_standby_names = '$slot_on_n1'");
psql_or_bail(2, "SELECT pg_reload_conf()");

ok(poll_query_until(1, "SELECT sync_state FROM pg_stat_replication "
                     . "WHERE application_name = '$slot_on_n2'", 'sync', 30),
   "n2's apply worker is a synchronous standby of n1");
ok(poll_query_until(2, "SELECT sync_state FROM pg_stat_replication "
                     . "WHERE application_name = '$slot_on_n1'", 'sync', 30),
   "n1's apply worker is a synchronous standby of n2");

sub write_both
{
    my ($id) = @_;
    for my $node (1, 2)
    {
        my $port = $node_ports->[$node - 1];
        system("$pg_bin/psql -X -q -p $port -d $dbname "
             . "-c \"INSERT INTO mut_t VALUES ($id + $node, $node)\" "
             . ">/dev/null 2>&1 &");
    }
    my $on1 = poll_query_until(1, "SELECT count(*) FROM mut_t WHERE id IN "
                              . "($id + 1, $id + 2)", '2', 30);
    my $on2 = poll_query_until(2, "SELECT count(*) FROM mut_t WHERE id IN "
                              . "($id + 1, $id + 2)", '2', 30);
    return $on1 && $on2;
}

# No commit may be left waiting for the other node.
sub no_commit_waits
{
    my ($when) = @_;
    for my $node (1, 2)
    {
        ok(poll_query_until($node, "SELECT count(*) FROM pg_stat_activity "
                             . "WHERE wait_event = 'SyncRep'", '0', 30),
           "no commit waits on n$node $when");
    }
}

ok(write_both(10), 'writes on both nodes replicate');
no_commit_waits('after the writes');

# A restarted apply worker queues a startup hold when a synchronous standby
# is configured.  Stop both apply workers and write WAL on both nodes while
# they are down, then start them together: each node's startup hold lies
# beyond anything the other node confirmed, and has to wait for feedback that
# the other node's apply worker holds back in turn.
#
# The commits run with synchronous_commit = local, as there is no standby to
# confirm them while the other node's apply worker is down.
my %sub  = (1 => 'sub_n1_n2', 2 => 'sub_n2_n1');
my %slot = (1 => $slot_on_n2,  2 => $slot_on_n1);    # served by the node
for my $node (1, 2)
{
    psql_or_bail($node, "SET synchronous_commit = local; "
                      . "SELECT spock.sub_disable('$sub{$node}')");
}
for my $node (1, 2)
{
    # The walsender that serves the other node's apply worker exits with it.
    my $other = 3 - $node;
    ok(poll_query_until($node, "SELECT count(*) FROM pg_stat_replication "
                         . "WHERE application_name = '$slot{$node}'", '0', 60),
       "the apply worker of n$other is gone from n$node");
}
for my $node (1, 2)
{
    psql_or_bail($node, "SELECT pg_logical_emit_message(false, 'mutual', 'x')");
}
for my $node (1, 2)
{
    psql_or_bail($node, "SET synchronous_commit = local; "
                      . "SELECT spock.sub_enable('$sub{$node}')");
}
for my $node (1, 2)
{
    ok(poll_query_until($node, "SELECT count(*) FROM pg_stat_activity "
                         . "WHERE application_name LIKE 'spock apply %' "
                         . "AND datname = '$dbname'", '1', 60),
       "apply worker started on n$node");
}

ok(write_both(20), 'writes replicate after the apply workers restart');
no_commit_waits('after the restart');

# The subscriptions are dropped with commits that would wait for the standby
# named by synchronous_standby_names.
for my $node (1, 2)
{
    psql_or_bail($node, "ALTER SYSTEM RESET synchronous_standby_names");
    psql_or_bail($node, "SELECT pg_reload_conf()");
}
$sync_names_set = 0;

destroy_cluster('Destroy test cluster');
done_testing();
