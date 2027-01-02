#!/usr/bin/env perl
#
# 041_core_connection_block.pl - the replication connection blocked by a firewall
#
# tier: weekly
#
# A firewall that briefly blocks the connection between an apply worker
# and its provider is a connection loss, not an apply error: the worker
# must keep retrying rather than disable its subscription, and once the
# connection is back every transaction committed during the outage must
# arrive, with nothing in the exception log.  The test uses iptables to
# reject the TCP flow with a reset, so the broken connection is noticed at
# once and reconnects fail fast.
#
# The harness drives both nodes over 127.0.0.1, so the provider also
# listens on 127.0.0.2 and the subscription connects there; only that
# address is blocked.  Whether iptables tears the established connection
# down or merely stalls it is host dependent (over loopback it often
# stalls); both are safe and the test reports which happened.  It needs
# iptables as root or through passwordless sudo and skips without them.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster node_port node_datadir
                 append_conf restart_node set_guc psql_or_bail scalar_query
                 wait_for_sub_status wait_for_table_count poll_query_until
                 apply_worker_pid);

chomp(my $iptables = `command -v iptables 2>/dev/null`);
plan skip_all => 'iptables not found in PATH' unless $iptables;

my @IPT;
if ($> == 0) {
    @IPT = ($iptables);
} elsif (system("sudo -n $iptables -S OUTPUT >/dev/null 2>&1") == 0) {
    @IPT = ('sudo', '-n', $iptables);
} else {
    plan skip_all => 'iptables needs root or passwordless sudo';
}

my $BLOCKED_HOST = '127.0.0.2';
my @RULES;
my %installed;

sub block_connection {
    for my $r (@RULES) {
        my ($chain, @spec) = @$r;
        $installed{"@$r"} = $r if system(@IPT, '-I', $chain, @spec) == 0;
    }
    return scalar keys %installed;
}

sub unblock_connection {
    for my $key (keys %installed) {
        my ($chain, @spec) = @{ $installed{$key} };
        system(@IPT, '-D', $chain, @spec);
        delete $installed{$key};
    }
}

# Remove the rules even if the test dies.
END { unblock_connection() if %installed }

create_cluster(2, 'two-node cluster');

note('provider reachable on a second loopback address');
my $p1 = node_port(1);
append_conf(1, "listen_addresses = '127.0.0.1,$BLOCKED_HOST'");
open(my $hba, '>>', node_datadir(1) . '/pg_hba.conf') or die "cannot append to pg_hba.conf: $!";
print $hba "host all all 127.0.0.0/8 trust\n";
close($hba);
restart_node(1);
# A stalled walsender should give up quickly rather than hold the slot.
set_guc(1, 'wal_sender_timeout', '5s');

@RULES = (
    ['OUTPUT', '-p', 'tcp', '-d', $BLOCKED_HOST, '--dport', $p1, '-j', 'REJECT', '--reject-with', 'tcp-reset'],
    ['INPUT',  '-p', 'tcp', '-s', $BLOCKED_HOST, '--sport', $p1, '-j', 'REJECT', '--reject-with', 'tcp-reset'],
);

psql_or_bail(1, "CREATE TABLE public.t_block (id int PRIMARY KEY, v text)");
psql_or_bail(2, "CREATE TABLE public.t_block (id int PRIMARY KEY, v text)");
psql_or_bail(2, "SELECT spock.sub_create('sub_block', " .
                "'host=$BLOCKED_HOST dbname=regression port=$p1 user=regression password=regression', " .
                "ARRAY['default', 'default_insert_only'], false, false)");
ok(wait_for_sub_status(2, 'sub_block', 'replicating', 60), 'the subscription replicates over the second address');

psql_or_bail(1, "INSERT INTO t_block SELECT g, 'pre_' || g FROM generate_series(1, 50) g");
ok(wait_for_table_count(2, 't_block', 50), '50 rows replicated before the block');
my $walsender_before = scalar_query(1, "SELECT pid FROM pg_stat_replication WHERE state = 'streaming' LIMIT 1");
like($walsender_before, qr/^\d+$/, "the provider has a streaming walsender (pid $walsender_before)");
my $worker_before = apply_worker_pid(2, 'sub_block');

note('connection blocked');
is(block_connection(), scalar(@RULES), 'iptables rejects both directions of the replication flow');
psql_or_bail(1, "INSERT INTO t_block SELECT g, 'mid_' || g FROM generate_series(51, 100) g");

# Give the block time to be noticed: either the walsender goes away (torn
# down) or the ten seconds pass (stalled).  Both are reported, not asserted.
my $torn_down = poll_query_until(1, "SELECT count(*) = 0 FROM pg_stat_replication WHERE pid = $walsender_before", 't', 10);
note($torn_down ? "the connection was torn down (walsender $walsender_before gone)"
                : "the connection stalled (walsender $walsender_before still present)");

is(scalar_query(2, "SELECT count(*) FROM t_block WHERE v LIKE 'mid_%'"), '0',
   'rows committed during the outage do not reach the subscriber while blocked');
is(scalar_query(2, "SELECT sub_enabled FROM spock.subscription WHERE sub_name = 'sub_block'"), 't',
   'a connection error does not disable the subscription');

note('connection restored');
unblock_connection();
ok(wait_for_sub_status(2, 'sub_block', 'replicating', 60), 'the subscription replicates again after the block is lifted');
my $walsender_after = scalar_query(1, "SELECT pid FROM pg_stat_replication WHERE state = 'streaming' LIMIT 1");
note($walsender_after ne $walsender_before ? "reconnected: new walsender $walsender_after"
                                           : "the stalled connection resumed on walsender $walsender_after");
note((apply_worker_pid(2, 'sub_block') // '') ne $worker_before ? 'the apply worker restarted'
                                                        : 'the apply worker survived the outage');
ok(wait_for_table_count(2, 't_block', 100, 60), 'all 100 rows are on the subscriber: nothing was lost across the outage');
is(scalar_query(2, "SELECT count(*) FROM spock.exception_log"), '0',
   'the connection loss produced no exception log entry');

destroy_cluster('teardown');
done_testing();
