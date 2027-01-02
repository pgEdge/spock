#!/usr/bin/env perl
#
# 707_zodan_add_node_mixed_version.pl - add_node joins a current-version node to an older-version cluster
#
# tier: weekly
#
# A cluster is upgraded by adding nodes that run a newer spock to nodes
# that still run the older one.  spock.add_node() must accept a new node
# whose version is the same or newer than every existing node's, report
# the mixed-version add, and refuse an older new node; the sync worker must
# read an older provider's progress catalog; and replication, DDL included,
# must flow in every direction afterwards.
#
# Two layouts, chosen by ZODAN_SCENARIO:
#   chain (default)  n1 runs the old version alone.  n2 (new version) joins
#                    it, making the cluster mixed.  n3 (new version) then
#                    joins the mixed cluster, from n2 by default.
#   pair             n1 and n2 run the old version, cross-wired.  n3 (new
#                    version) joins from n1.
#
# The old spock is built from ZODAN_OLD_REF (default v5_STABLE) and the new
# one from HEAD, each into its own copy of the PostgreSQL install
# (SpockTest::spock_build_tree), so a node started from a tree runs that
# spock like a separate install on another host.  The trees are kept
# between runs.  Other knobs: ZODAN_N3_SRC (chain only: n2 or n1),
# ZODAN_LOAD=1 runs a pgbench load on the existing nodes during the join.
# Skips when the old ref cannot be built against this server.

use strict;
use warnings;
use lib 't';
use Test::More;
use IPC::Run ();
use SpockTest qw(create_cluster cross_wire destroy_cluster psql psql_or_bail
                 psql_fails scalar_query node_conninfo node_port pg_bin
                 stop_node start_node set_guc spock_build_tree repo_root
                 zodan_load zodan_add_node wait_for_sub_status
                 poll_query_until log_matches);

my $SCENARIO = $ENV{ZODAN_SCENARIO} // 'chain';
my $N3_SRC   = $ENV{ZODAN_N3_SRC} // 'n2';
my $OLD_REF  = $ENV{ZODAN_OLD_REF} // 'v5_STABLE';
my $LOAD     = $ENV{ZODAN_LOAD} // 0;
die "ZODAN_SCENARIO must be chain or pair\n" unless $SCENARIO =~ /^(chain|pair)$/;
die "ZODAN_N3_SRC must be n1 or n2\n" unless $N3_SRC =~ /^n[12]$/;
die "ZODAN_OLD_REF '$OLD_REF' does not look like a git ref\n"
    unless $OLD_REF =~ m{^[A-Za-z0-9][A-Za-z0-9._/-]*$};

my $old_bin = spock_build_tree($OLD_REF, 'old');
plan skip_all => "spock $OLD_REF cannot be built against this PostgreSQL (no "
    . "check_simple_rowfilter_expr export, see spock_build_tree)" unless $old_bin;
my $new_bin = spock_build_tree('HEAD', 'head');

# The spock version a tree installs, from its control file.
sub tree_version {
    my ($bin) = @_;
    my $sharedir = `"$bin/pg_config" --sharedir`;
    chomp $sharedir;
    my $ctl = "$sharedir/extension/spock.control";
    open(my $fh, '<', $ctl) or die "cannot read $ctl: $!";
    my ($v) = map { /default_version\s*=\s*'([^']+)'/ ? $1 : () } <$fh>;
    close($fh);
    return $v;
}
my $old_version = tree_version($old_bin);
my $new_version = tree_version($new_bin);
my $mixed = $old_version ne $new_version;

# Poll until $sql gives the same answer on both nodes.
sub wait_equal {
    my ($a, $b, $sql, $timeout, $name) = @_;
    my ($va, $vb);
    for (1 .. ($timeout // 120) * 2) {
        $va = scalar_query($a, $sql);
        $vb = scalar_query($b, $sql);
        last if defined $va && defined $vb && $va eq $vb;
        select(undef, undef, undef, 0.5);
    }
    is($vb, $va, $name);
}

# ---------------------------------------------------------------------------
note("n1 on spock $old_version, n2 on " . ($SCENARIO eq 'pair' ? $old_version : $new_version) . ", n3 on $new_version");
# ---------------------------------------------------------------------------

create_cluster(3, 'three instances, to be re-versioned');
my @bin = ($old_bin, $SCENARIO eq 'pair' ? $old_bin : $new_bin, $new_bin);
for my $node (1 .. 3) {
    psql_or_bail($node, "DROP EXTENSION IF EXISTS spock CASCADE");
    stop_node($node);
    start_node($node, bin => $bin[$node - 1]);
    psql_or_bail($node, "CREATE EXTENSION spock");
    is(scalar_query($node, "SELECT spock.spock_version()"), tree_version($bin[$node - 1]),
       "n$node runs spock " . tree_version($bin[$node - 1]));
}
# zodan lives on each node that is added; its objects are in the spock
# schema, which the structure sync of a later join leaves out.
zodan_load($_) for ($SCENARIO eq 'chain' ? (2, 3) : (3));

# Run add_node for n$new from n$src with the procedure's output kept; the
# test ends early when the join fails, since nothing after it can hold.
sub join_node {
    my ($new, $src) = @_;
    note("adding n$new (" . scalar_query($new, "SELECT spock.spock_version()") . ") from n$src ("
         . scalar_query($src, "SELECT spock.spock_version()") . ")");
    my $t0 = time();
    my ($rc, $out, $err) = zodan_add_node($new, $src);
    is($rc, 0, "add_node n$new from n$src completes without error (" . (time() - $t0) . "s)");
    if ($rc != 0) {
        diag("add_node output tail:\n" . join("\n", (split /\n/, $err)[-25 .. -1]));
        destroy_cluster('teardown after a failed join');
        done_testing();
        exit 0;
    }
    return $err;
}

# Nodes first, then data: tables created on a node that exists are added
# to its replication sets, which is what the later syncs copy.
my $accounts = "SELECT sum(abalance), sum(aid), count(*) FROM pgbench_accounts";
my ($out_n2, $out_n3);
psql_or_bail(1, "SELECT spock.node_create('n1', '" . node_conninfo(1) . "')");
if ($SCENARIO eq 'pair') {
    psql_or_bail(2, "SELECT spock.node_create('n2', '" . node_conninfo(2) . "')");
    cross_wire(2, ['n1', 'n2'], "n1 and n2 replicate to each other, both $old_version");
}
system(pg_bin() . "/pgbench", '-i', '-s', 1, '-p', node_port(1), '-U', 'regression', 'regression') == 0
    or BAIL_OUT('pgbench -i failed');
is(scalar_query(1, "SELECT count(*) FROM spock.tables WHERE set_name IS NOT NULL AND relname LIKE 'pgbench_%'"),
   '4', 'the pgbench tables are in replication sets on n1');
if ($SCENARIO eq 'pair') {
    ok(poll_query_until(2, "SELECT count(*) FROM pgbench_accounts", '100000', 180), 'the pgbench data replicated to n2');
} else {
    $out_n2 = join_node(2, 1);
    ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 120), 'n2 replicates from n1');
    ok(wait_for_sub_status(1, 'sub_n2_n1', 'replicating', 120), 'n1 replicates from n2');
    ok(poll_query_until(2, "SELECT count(*) FROM pgbench_accounts", '100000', 180), 'the pgbench data is on n2 after the join');
}

# ---------------------------------------------------------------------------
note('n3 joins the cluster');
# ---------------------------------------------------------------------------

my (@pgb, @pgb_out, @pgb_err);
if ($LOAD) {
    set_guc(3, 'spock.exception_behaviour', 'transdiscard');
    for my $i (0, 1) {
        my $file = repo_root() . '/samples/Z0DAN/n' . ($i + 1) . '.pgb';
        $pgb_out[$i] = '';
        $pgb_err[$i] = '';
        $pgb[$i] = IPC::Run::start(
            [ pg_bin() . '/pgbench', '-n', '-f', $file, '-T', 600, '-j', 2, '-c', 2,
              '-p', node_port($i + 1), '-U', 'regression', 'regression' ],
            '>', \$pgb_out[$i], '2>', \$pgb_err[$i]);
    }
    ok(poll_query_until($_, "SELECT count(*) >= 2 FROM pg_stat_activity WHERE application_name = 'pgbench'", 't', 60),
       "pgbench writes to n$_") for 1, 2;
}

my $n3_src = $SCENARIO eq 'pair' ? 1 : substr($N3_SRC, 1);
$out_n3 = join_node(3, $n3_src);
if ($LOAD) {
    for my $i (0, 1) { $pgb[$i]->kill_kill; $pgb[$i]->finish }
}

ok(wait_for_sub_status(3, 'sub_n1_n3', 'replicating', 120), 'n3 replicates from n1');
ok(wait_for_sub_status(3, 'sub_n2_n3', 'replicating', 120), 'n3 replicates from n2');
ok(wait_for_sub_status(1, 'sub_n3_n1', 'replicating', 120), 'n1 replicates from n3');
ok(wait_for_sub_status(2, 'sub_n3_n2', 'replicating', 120), 'n2 replicates from n3');
wait_equal(1, 2, $accounts, 300, 'n1 and n2 hold the same accounts');
wait_equal(1, 3, $accounts, 300, 'n3 holds the same accounts as n1');

# ---------------------------------------------------------------------------
note('three-way traffic after the join, DDL from the old node included');
# ---------------------------------------------------------------------------

psql_or_bail(1, "CREATE TABLE public.mixed_test (id int PRIMARY KEY, src text)");
ok(poll_query_until($_, "SELECT count(*) FROM pg_tables WHERE tablename = 'mixed_test'", '1', 60),
   "DDL from n1 ($old_version) reached n$_") for 2, 3;
psql_or_bail($_, "INSERT INTO public.mixed_test VALUES ($_, 'n$_')") for 1 .. 3;
ok(poll_query_until($_, "SELECT count(*) FROM public.mixed_test", '3', 90), "n$_ sees the rows of all three nodes") for 1 .. 3;
psql_or_bail(3, "UPDATE public.mixed_test SET src = 'n3-upd' WHERE id = 1");
ok(poll_query_until(1, "SELECT src FROM public.mixed_test WHERE id = 1", 'n3-upd', 60),
   "an UPDATE from n3 ($new_version) applied on n1 ($old_version)");

# ---------------------------------------------------------------------------
note('the version rule of check_spock_version_compatibility');
# ---------------------------------------------------------------------------

# The accepting path is the add_node calls above; here are the notices
# they must have produced and the rejection, by calling the procedure
# directly with an old node in the "new node" role.
SKIP: {
    skip "both builds install spock $new_version, so no add was mixed-version", 3 unless $mixed;
    if ($out_n2) {
        my @n = $out_n2 =~ /(Mixed-version add: new node runs Spock \Q$new_version\E, existing nodes run: n1 \Q$old_version\E)/g;
        is(scalar @n, 1, "add_node n2 reported the mixed-version add ($old_version node, $new_version new node)");
    } else {
        pass('no mixed-version add of n2 in this scenario');
    }
    my @n = $out_n3 =~ /(Mixed-version add: new node runs Spock \Q$new_version\E, existing nodes run: .*n1 \Q$old_version\E)/g;
    is(scalar @n, 1, "add_node n3 reported the mixed-version add (existing nodes include n1 $old_version)");
    psql_fails(3, "CALL spock.check_spock_version_compatibility('" . node_conninfo(3) . "', '" . node_conninfo(1) . "')",
        qr/new node has version \Q$old_version\E, but source node has version \Q$new_version\E\. The new node must run the same or a newer major\.minor version than every existing node/,
        "the rule rejects an older new node ($old_version) via a $new_version source");
}
if ($mixed) {
    psql_fails(3, "CALL spock.check_spock_version_compatibility('" . node_conninfo(1) . "', '" . node_conninfo(1) . "')",
        qr/new node has version \Q$old_version\E, but node n[23] has version \Q$new_version\E\. The new node must run the same or a newer major\.minor version than every existing node/,
        "the rule rejects an older new node ($old_version) via a $old_version source when a $new_version node exists");
}

# ---------------------------------------------------------------------------
note('a single-table resync from the old provider');
# ---------------------------------------------------------------------------

# copy_tables_data() and read_provider_progress() read the provider's
# spock.progress directly: the other place the sync worker must understand
# an older provider's catalog.  read_provider_progress() logs one "read
# provider progress" line per peer.
my $adjusted_before = log_matches(3, qr/SPOCK: read provider progress/, 0);
psql_or_bail(1, "UPDATE pgbench_branches SET bbalance = bbalance + 1");
psql_or_bail(3, "SELECT spock.sub_resync_table('sub_n1_n3', 'pgbench_branches')");
ok(poll_query_until(3, "SELECT status FROM spock.sub_show_table('sub_n1_n3', 'pgbench_branches')", 'replicating', 120),
   "the resync of pgbench_branches on n3 from n1 ($old_version) completed");
cmp_ok(log_matches(3, qr/SPOCK: read provider progress/, 0), '>', $adjusted_before,
       "the resync read the provider's progress entries ($adjusted_before log lines before)");
wait_equal(1, 3, "SELECT sum(bbalance), count(*) FROM pgbench_branches", 120,
           'pgbench_branches is equal on n1 and n3 after the resync');

destroy_cluster('teardown');
done_testing();

END {
    for my $h (@pgb) {
        next unless ref $h;
        eval { $h->kill_kill; $h->finish };
    }
}
