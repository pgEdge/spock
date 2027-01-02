#!/usr/bin/env perl
#
# 407_conflict_tiebreaker_full_mesh.pl - the last_update_wins tiebreaker in a
#                                        three-node full mesh
#
# tier: daily
#
# When two writes carry the same commit timestamp, last_update_wins picks
# the winner from the tiebreaker value of the two nodes that made the
# writes.  Two guards live here.  First, a transaction that updates the
# same row twice makes the second update meet a local row whose xmin is the
# apply transaction itself, so local and remote timestamps are equal and
# the tiebreaker runs with both sides being the same origin: it must apply
# the change quietly, not warn about equal tiebreaker values.  Second, in a
# mesh a node applies conflicts between two *other* nodes' writes: it must
# compare the tiebreakers of the row's real origin and the incoming origin,
# never its own, or it picks a different winner than the two writers did
# and the cluster diverges.
#
# Whether two independently committed transactions land in the same
# commit-timestamp tick is a race no test can force, so the mesh section
# attaches the 'spock-conflict-force-tie' injection point, which makes every
# timestamp-based resolution take the tiebreaker branch.  That section needs
# PostgreSQL 18 or later built with --enable-injection-points and is skipped
# otherwise; the rest of the file runs everywhere.

use strict;
use warnings;
use lib 't';
use Test::More;
use IPC::Run;
use SpockTest qw(create_cluster cross_wire destroy_cluster set_guc
                 psql_or_bail scalar_query sync_nodes wait_for_row
                 poll_query_until pg_bin pg_major node_port
                 log_offset log_since wait_for_log);

my $pkglibdir = `"@{[pg_bin()]}/pg_config" --pkglibdir`;
chomp $pkglibdir;
my $has_injection_points = -e "$pkglibdir/injection_points.so"
                        || -e "$pkglibdir/injection_points.dylib";

create_cluster(3, 'three-node cluster');
cross_wire(3, ['n1', 'n2', 'n3'], 'full mesh among n1, n2 and n3');

note('tiebreaker values');

# A node's tiebreaker is the "tiebreaker" key of its info, falling back to
# the node id, which is unique across the cluster.
my $effective = "coalesce(info->>'tiebreaker', node_id::text)";
is(scalar_query(1, "SELECT count(*) FROM spock.node"), '3', 'n1 knows all three nodes');
is(scalar_query(1, "SELECT count(DISTINCT $effective) FROM spock.node"), '3',
   'the effective tiebreaker values of the three nodes are distinct');
psql_or_bail(1, "SELECT spock.node_alter(p_info_patch := '{\"tiebreaker\": 7}')");
is(scalar_query(1, "SELECT $effective FROM spock.node WHERE node_name = 'n1'"), '7',
   'node_alter sets an explicit tiebreaker value');
ok(poll_query_until(2, "SELECT info->>'tiebreaker' FROM spock.node WHERE node_name = 'n1'", '7'),
   'the explicit tiebreaker value propagates to n2');

note('same row updated twice in one transaction');

psql_or_bail(1, "CREATE TABLE tie_t (id int PRIMARY KEY, val text)");
psql_or_bail(1, "INSERT INTO tie_t VALUES (1, 'initial')");
ok(sync_nodes(1, 2) && sync_nodes(1, 3), 'the row replicated to n2 and n3');

my @off = (undef, map { log_offset($_) } 1 .. 3);
psql_or_bail(1, "BEGIN; UPDATE tie_t SET val = 'first' WHERE id = 1; UPDATE tie_t SET val = 'second' WHERE id = 1; COMMIT");
ok(sync_nodes(1, 2) && sync_nodes(1, 3), 'the double update replicated to n2 and n3');
for my $n (2, 3) {
    is(scalar_query($n, "SELECT val FROM tie_t WHERE id = 1"), 'second',
       "n$n holds the second value");
    unlike(log_since($n, $off[$n]), qr/equal tiebreaker|tiebreaker.*equal/i,
           "n$n does not warn about equal tiebreaker values");
}

note('forced tie resolved by a third node');

SKIP: {
    skip "needs PostgreSQL 18 or later (found PG@{[pg_major()]}) for the forced-tie injection point", 3
        if pg_major() < 18;
    skip "server not built with --enable-injection-points (no injection_points module in $pkglibdir)", 3
        unless $has_injection_points;

    # The injection point lives in every node's apply worker, so each node
    # preloads the module.
    for my $n (1, 2, 3) {
        set_guc($n, 'shared_preload_libraries', 'spock, injection_points', restart => 1);
        # DDL replication may already have carried CREATE EXTENSION over.
        psql_or_bail($n, "CREATE EXTENSION IF NOT EXISTS injection_points");
        psql_or_bail($n, "SELECT injection_points_attach('spock-conflict-force-tie', 'notice')");
    }

    # A psql session that keeps its transaction open between statements.
    sub start_session {
        my ($n) = @_;
        my %h = (in => '', out => '', node => $n);
        $h{run} = IPC::Run::start(
            [ pg_bin() . '/psql', '-X', '-q', '-A', '-t', '-v', 'ON_ERROR_STOP=1',
              '-p', node_port($n), '-d', 'regression', '-U', 'regression' ],
            '<', \$h{in}, '>', \$h{out}, '2>&1', IPC::Run::timeout(120));
        return \%h;
    }
    sub session_run {
        my ($h, $sql, $marker) = @_;
        $h->{in} .= "$sql\nSELECT '$marker';\n";
        until ($h->{out} =~ /\Q$marker\E/) {
            BAIL_OUT("session on n$h->{node} ended early: $h->{out}")
                unless $h->{run}->pumpable;
            $h->{run}->pump;
        }
    }
    sub session_finish {
        my ($h) = @_;
        $h->{in} .= "\\q\n";
        $h->{run}->finish
            or BAIL_OUT("session on n$h->{node} failed (status "
                        . $h->{run}->full_result . "): $h->{out}");
    }

    my $num_trials = 5;
    my (@mismatches, @untiebroken);

    for my $id (1 .. $num_trials) {
        my $trial_off = log_offset(3);
        psql_or_bail(1, "INSERT INTO tie_t VALUES (100 + $id, 'seed')");
        for my $n (2, 3) {
            wait_for_row($n, 'tie_t', "id = 100 + $id")
                or BAIL_OUT("trial $id: seed row never reached n$n");
        }

        # Each node updates the row in an open transaction and neither
        # commits until both have, so each applies the other's change as a
        # conflict with its own: the case a tie stands for.
        my $s1 = start_session(1);
        my $s2 = start_session(2);
        session_run($s1, "BEGIN; UPDATE tie_t SET val = 'from_n1' WHERE id = 100 + $id;", 'n1-updated');
        session_run($s2, "BEGIN; UPDATE tie_t SET val = 'from_n2' WHERE id = 100 + $id;", 'n2-updated');
        $s1->{in} .= "COMMIT;\n";
        $s2->{in} .= "COMMIT;\n";
        session_finish($s1);
        session_finish($s2);

        # n1 and n2 see each other's write directly; n3 must agree with them.
        for my $pair ([1, 2], [2, 1], [1, 3], [2, 3]) {
            sync_nodes(@$pair, undef, 60) or BAIL_OUT("trial $id: n$pair->[1] did not catch up with n$pair->[0]");
        }
        my @v = map { scalar_query($_, "SELECT val FROM tie_t WHERE id = 100 + $id") } 1 .. 3;
        BAIL_OUT("trial $id: n1 and n2 did not converge on a resolved value (n1=$v[0] n2=$v[1])")
            unless $v[0] eq $v[1] && $v[0] =~ /^from_n[12]$/;
        push @mismatches, "trial $id: n1=$v[0] n2=$v[1] n3=$v[2]" if $v[2] ne $v[0];

        # Convergence alone could come from an uncontested apply of the
        # winning write; the forced tie must have been taken on n3.
        push @untiebroken, $id
            unless wait_for_log(3, qr/by tiebreaker/, $trial_off, 15);
    }
    pass("fired $num_trials conflict trials under a forced tie");
    diag("trial $_: no \"by tiebreaker\" line on n3") for @untiebroken;
    is(scalar @untiebroken, 0, 'the tiebreaker ran on n3 for every trial');
    diag($_) for @mismatches;
    is(scalar @mismatches, 0, 'n3 resolves every tie to the winner n1 and n2 agreed on');
}

destroy_cluster('teardown');
done_testing();
