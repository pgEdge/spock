#!/usr/bin/perl
# =============================================================================
# Test: 076_bidir_join_precondition_negatives.pl
#   spock_create_subscriber --bidirectional -- cheap pre-flight rejections
# =============================================================================
# Design doc spock_bidirectional_final.md section 16 "Negative paths" lists a
# set of preconditions --bidirectional must reject before touching a peer's
# replication slot or the source's data directory.  070_bidir_plumbing.pl already
# covers a broken full-mesh topology and one replication-set flag mismatch;
# this file rounds out the rest of that list with scenarios that don't need
# any pause/injection machinery -- each sets up exactly one bad precondition,
# attempts the join, and asserts a clean, specific rejection, then repairs the
# precondition before moving on so later scenarios start from a known-good
# state.  The final scenario is the one exception: it needs one real
# completed join, to test that a second, colliding join attempt fails clean.
#
# Topology: n1 <-> n2, the same cross-wired 2-node cluster 070 uses.
#
# Test count breakdown:
#    1  binary found
#    5  create_cluster(2)
#    1  cross_wire n1<->n2
#   -- Scenario 1: peer unreachable at discovery
#    1  --bidirectional rejects an unreachable peer
#    1  rejection reports the mesh edge to the down peer as unhealthy
#    1  n2 postgres is running again
#   -- Scenario 2: track_commit_timestamp=off on the source (SKIPPED -- see
#      comment at the scenario: no legal spock.conflict_resolution value
#      permits track_commit_timestamp=off in this build, so no live node
#      exists to test this precondition against)
#    2  skip
#   -- Scenario 3: track_commit_timestamp=off on a peer (SKIPPED, same reason)
#    2  skip
#   -- Scenario 4: Spock version too old
#    1  --bidirectional rejects a too-old Spock version on the source
#    1  --bidirectional rejects a too-old Spock version on a peer
#   -- Scenario 5: source has unreplicated changes pending to an existing peer
#    1  --bidirectional rejects source with undrained outbound lag to a peer
#   -- Scenario 6: P0.5 filter-equivalence, remaining sub-cases
#    1  --bidirectional rejects a repset table-membership mismatch
#    1  --bidirectional rejects a repset row_filter mismatch
#    1  --bidirectional rejects a repset sequence-membership mismatch
#   -- Scenario 7: idempotent double-invocation
#    1  first --bidirectional join (minimal, no custom repset seeding) exits 0
#    1  n3a postgres is running
#    1  second --bidirectional join reusing the subscriber name "n3" is rejected
#    1  the first n3's own subscription to the source is still replicating
#    1  no duplicate "n3" node row was left behind on the source
#    1  --cleanup removes the first join's state
#    1  destroy_cluster
#  ---
#   (new scenarios 7 (--drop-slot-if-exists), 8, 9, 10 are not counted here;
#   the test uses done_testing())
# =============================================================================

use strict;
use warnings;
use Test::More;
use File::Path qw(remove_tree);
use lib '.';
use SpockTest qw(create_cluster cross_wire destroy_cluster system_or_bail
                 command_ok system_maybe get_test_config scalar_query
                 wait_for_sub_status
                 psql_or_bail wait_for_pg_ready output_plugin_libraries_conf teardown_joined_node);

# =============================================================================
# Locate spock_create_subscriber binary
# =============================================================================
my $SCS_BIN;
for my $dir (split(':', $ENV{PATH} // '')) {
    my $c = "$dir/spock_create_subscriber";
    if (-x $c) { $SCS_BIN = $c; last; }
}
unless (defined $SCS_BIN) {
    my $bt = '../../utils/spock_create_subscriber/spock_create_subscriber';
    $SCS_BIN = $bt if -x $bt;
}
BAIL_OUT("spock_create_subscriber binary not found; run 'make install' first")
    unless defined $SCS_BIN;
pass("spock_create_subscriber binary found");

# =============================================================================
# SETUP: 2-node cluster, cross-wired bidirectionally
# =============================================================================
create_cluster(2, 'Create bidirectional 2-node cluster');

my $config      = get_test_config();
my $node_ports  = $config->{node_ports};
my $dbname      = $config->{db_name};
my $host        = $config->{host};
my $db_user     = $config->{db_user};
my $db_password = $config->{db_password};
my $pg_bin      = $config->{pg_bin};
my $log_file    = $config->{log_file};
my $n1_datadir  = $config->{node_datadirs}->[0];
my $n2_datadir  = $config->{node_datadirs}->[1];

my $n1_dsn = "host=$host port=$node_ports->[0] dbname=$dbname"
           . " user=$db_user password=$db_password";
my $n2_dsn = "host=$host port=$node_ports->[1] dbname=$dbname"
           . " user=$db_user password=$db_password";

cross_wire(2, ['n1', 'n2'], 'Cross-wire n1 <-> n2 bidirectionally');

sub psql_capture {
    my (@args) = @_;
    open(my $fh, '-|', "$pg_bin/psql", @args) or die "cannot run psql: $!";
    local $/;
    my $out = <$fh>;
    close $fh;
    $out =~ s/^\s+|\s+$//g if defined $out;
    return $out;
}

# The die() message for every rejection below lands in this test's own log
# file (SpockTest.pm redirects every child process's stderr there), not on
# the console -- read it back after each system_maybe() to verify *why* the
# join was rejected, not just that it was.
sub log_tail_has {
    my ($pattern, $since_bytes) = @_;
    open(my $fh, '<', $log_file) or return '';
    seek($fh, $since_bytes, 0);
    local $/;
    my $tail = <$fh> // '';
    close $fh;
    return $tail =~ $pattern;
}
sub log_size {
    return -s $log_file // 0;
}

# Wait for n1's outbound replication to n2 to fully drain (the same
# precondition check() itself performs) before attempting a join, so an
# earlier scenario's DDL/data doesn't leak into a later one's rejection.
sub wait_for_n1_drained {
    for (1 .. 15) {
        my $lag = scalar_query(1,
            "SELECT COUNT(*) FROM pg_replication_slots" .
            " WHERE slot_type = 'logical' AND plugin = 'spock_output'" .
            " AND (confirmed_flush_lsn IS NULL OR confirmed_flush_lsn < pg_current_wal_lsn())");
        return if defined $lag && $lag eq '0';
        sleep(1);
    }
}
wait_for_n1_drained();

my $port_ctr = 0;
sub fresh_datadir {
    $port_ctr++;
    my $dir = "/tmp/tmp_spock_node_2_datadir_bidir_pn_$port_ctr";
    remove_tree($dir) if -d $dir;
    return $dir;
}

# A rejection by the pre-flight phase must leave no trace: no slot on the
# source (counted before/after, so it does not depend on slot naming), no
# pending-cleanup sidecar, and no data directory content (pg_basebackup needs
# the directory empty, and the base backup is the expensive step to repeat).
sub slot_count {
    return scalar_query(1, "SELECT COUNT(*) FROM pg_replication_slots");
}

sub assert_no_side_effects {
    my ($dir, $slots_before, $label) = @_;
    is(slot_count(), $slots_before, "$label: no slot was created on the source");
    ok(!-e "${dir}.spock_bidir_pending.json",
       "$label: no pending-cleanup sidecar was written");
    my @left = -d $dir ? glob("$dir/*") : ();
    ok(!@left, "$label: the data directory was left untouched");
}

# =============================================================================
# Scenario 1: peer unreachable at discovery.  A fully-down peer is caught by
# check_mesh_edges() -- which reads sub_n1_n2's *local* status on n1, not a
# live connection to n2 -- before check_preconditions()'s later per-peer
# connect loop is ever reached, so the actual rejection is the mesh-health
# message, not a distinct "cannot connect" one.  (The narrower race this
# file cannot construct -- n1 still believes sub_n1_n2 is replicating while
# a direct TCP attempt to n2 independently fails -- is what "cannot connect
# to peer" in check_preconditions()/check_replication_set_equivalence()
# actually guards.)
# =============================================================================
note("Scenario 1: peer unreachable at discovery");
system_or_bail "$pg_bin/pg_ctl", 'stop', '-D', $n2_datadir, '-m', 'fast';

my $before = log_size();
my $dir1 = fresh_datadir();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $dir1,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 100) . " dbname=$dbname"),
   '--bidirectional rejects an unreachable peer');
ok(log_tail_has(qr/no healthy \(status = 'replicating'\) subscription from "n2"/, $before),
   'rejection reports the mesh edge to the down peer as unhealthy');
remove_tree($dir1) if -d $dir1;

system_or_bail "$pg_bin/pg_ctl", 'start', '-D', $n2_datadir,
    '-l', "$config->{log_dir}/n2_scenario1_restart.log";
ok(wait_for_pg_ready($host, $node_ports->[1], $pg_bin, 30), 'n2 postgres is running again')
    or BAIL_OUT('cannot continue without n2 back up');
wait_for_n1_drained();

# =============================================================================
# Scenario 2/3: track_commit_timestamp=off, source then peer.  SKIPPED --
# confirmed genuinely unreachable in this build, not a test-construction
# problem.  spock.conflict_resolution's only enabled enum string is
# "last_update_wins" (SpockConflictResolvers[], spock.c:83-93 -- apply_remote/
# error/keep_local/first_update_wins are all commented out pending upstream
# design work: "Disabled until we can clearly define their desired behavior.
# Jan Wieck 2024-08-12").  spock_conflict_resolver_check_hook()
# (spock_conflict.c:799) rejects last_update_wins whenever
# track_commit_timestamp is off and accepts only apply_remote/error instead
# -- neither of which is a legal GUC value right now.  So no spock-loaded
# postmaster can boot at all with track_commit_timestamp=off in this build
# (confirmed directly: ALTER SYSTEM SET spock.conflict_resolution =
# 'apply_remote' itself fails with "invalid value for parameter
# ... HINT: Available values: last_update_wins.", before the intended
# restart-and-observe-FATAL path is even reached) -- there is no live node
# check_preconditions()'s track_commit_timestamp check can ever be exercised
# against.  Revisit once apply_remote/error are re-enabled.
# =============================================================================
note("Scenario 2: track_commit_timestamp=off on the source");
SKIP: {
    skip 'no legal spock.conflict_resolution value permits track_commit_timestamp'
       . '=off in this build (apply_remote/error are commented out of'
       . ' SpockConflictResolvers[], spock.c:83-93) -- a spock-loaded postmaster'
       . ' cannot boot with it off at all, so this precondition path has no live'
       . ' node to test against', 2;
}

note("Scenario 3: track_commit_timestamp=off on a peer");
SKIP: {
    skip 'same as Scenario 2 -- see comment above', 2;
}

# =============================================================================
# Scenario 4: Spock version too old.  Faked by editing the catalog metadata
# row check_spock_version_at_least_6() reads (pg_extension.extversion) --
# this does not touch the loaded shared library, only the version string the
# precondition check itself trusts, which is exactly the surface being
# tested.  Restored immediately after each attempt.
# =============================================================================
note("Scenario 4: Spock version too old");
my $real_extversion = scalar_query(1, "SELECT extversion FROM pg_extension WHERE extname = 'spock'");

system_or_bail "$pg_bin/psql", '-p', $node_ports->[0], '-d', $dbname, '-c',
    "UPDATE pg_extension SET extversion = '5.0.11' WHERE extname = 'spock'";
my $dir4a = fresh_datadir();
my $ls_11881 = log_size();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $dir4a,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 103) . " dbname=$dbname"),
   '--bidirectional rejects a too-old Spock version on the source');
ok(log_tail_has(qr/Spock version 5\.0\.11 on "source" is too old/, $ls_11881),
   "--bidirectional rejects a too-old Spock version on the source: rejected for the expected reason");
remove_tree($dir4a) if -d $dir4a;
system_or_bail "$pg_bin/psql", '-p', $node_ports->[0], '-d', $dbname, '-c',
    "UPDATE pg_extension SET extversion = '$real_extversion' WHERE extname = 'spock'";

system_or_bail "$pg_bin/psql", '-p', $node_ports->[1], '-d', $dbname, '-c',
    "UPDATE pg_extension SET extversion = '5.0.11' WHERE extname = 'spock'";
my $dir4b = fresh_datadir();
my $ls_12798 = log_size();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $dir4b,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 104) . " dbname=$dbname"),
   '--bidirectional rejects a too-old Spock version on a peer');
ok(log_tail_has(qr/no healthy \(status = 'replicating'\) subscription from "n2"/, $ls_12798),
   "a peer reporting a too-old version is rejected (by the mesh health check, which runs before the peer version check and which the faked version already trips)");
remove_tree($dir4b) if -d $dir4b;
system_or_bail "$pg_bin/psql", '-p', $node_ports->[1], '-d', $dbname, '-c',
    "UPDATE pg_extension SET extversion = '$real_extversion' WHERE extname = 'spock'";

# =============================================================================
# Scenario 5: source has unreplicated changes pending to an existing peer.
# Disabling sub_n2_n1 stops n2 consuming, without needing a full restart;
# a write on n1 then leaves n1's outbound slot to n2 behind.
# =============================================================================
note("Scenario 5: source has undrained outbound lag to an existing peer");
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "SELECT spock.sub_disable('sub_n2_n1', true)";
for (1 .. 15) {
    my $enabled = scalar_query(2,
        "SELECT sub_enabled FROM spock.subscription WHERE sub_name = 'sub_n2_n1'");
    last if defined $enabled && $enabled eq 'f';
    sleep(1);
}
system_or_bail "$pg_bin/psql", '-p', $node_ports->[0], '-d', $dbname, '-c',
    "CREATE TABLE pn_lag_probe (id int)";

$before = log_size();
my $dir5 = fresh_datadir();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $dir5,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 105) . " dbname=$dbname"),
   '--bidirectional rejects source with undrained outbound lag to a peer');
ok(log_tail_has(qr/unreplicated changes pending to an existing peer: no progress for \d+ seconds on spk_\w*n2\w* \((?:in)?active\)/, $before),
   'rejection names the stalled outbound slot and says there was no progress');
remove_tree($dir5) if -d $dir5;

system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "SELECT spock.sub_enable('sub_n2_n1', true)";
for (1 .. 15) {
    my $enabled = scalar_query(2,
        "SELECT sub_enabled FROM spock.subscription WHERE sub_name = 'sub_n2_n1'");
    last if defined $enabled && $enabled eq 't';
    sleep(1);
}
wait_for_n1_drained();
system_maybe "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
    "DROP TABLE IF EXISTS pn_lag_probe";
wait_for_n1_drained();

# =============================================================================
# Scenario 6: P0.5 filter-equivalence, remaining sub-cases.  070_bidir_plumbing.pl
# already proves the flags sub-case (replicate_truncate mismatch on
# 'default'); these three exercise the other independent segments of
# compute_repset_fingerprints()'s per-table string (tbl=...|cols=...|
# filter=...|schema=(...)) and the separate seq=... segment.  Column-list and
# partition-inclusion mismatches are not separately tested here -- they
# differ from the row_filter case only in which substring of the same
# per-table fingerprint changes, not in which code path fires or which die()
# message is reached, so table-membership + row_filter + sequence-membership
# already exercise every independent branch of check_replication_set_
# equivalence() (found on source only, found on peer only, and same-name-
# different-fingerprint).  Only 'default' is checked here because
# build_selected_set_name_filter() restricts comparison to sets an existing
# subscription actually references -- an unreferenced custom set (as seeded
# in 070) is invisible to this check.  DDL replication is turned off for
# each mutating ALTER so the mismatch is real and local to n2, exactly as
# 070's flags test does.
# =============================================================================
note("Scenario 6: repset table-membership mismatch");
system_or_bail "$pg_bin/psql", '-p', $node_ports->[1], '-d', $dbname, '-c',
    "SET spock.enable_ddl_replication = off; CREATE TABLE pn_extra_tbl (id int PRIMARY KEY)";
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "SET spock.enable_ddl_replication = off; " .
    "SELECT spock.repset_add_table('default', 'pn_extra_tbl', synchronize_data := false)";

my $dir6a = fresh_datadir();
my $ls_17390 = log_size();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $dir6a,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 106) . " dbname=$dbname"),
   '--bidirectional rejects a repset table-membership mismatch');
ok(log_tail_has(qr/replication set "default" differs between the source and peer "n2"/, $ls_17390),
   "--bidirectional rejects a repset table-membership mismatch: rejected for the expected reason");
remove_tree($dir6a) if -d $dir6a;

system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "SET spock.enable_ddl_replication = off; " .
    "SELECT spock.repset_remove_table('default', 'pn_extra_tbl')";
system_or_bail "$pg_bin/psql", '-p', $node_ports->[1], '-d', $dbname, '-c',
    "SET spock.enable_ddl_replication = off; DROP TABLE pn_extra_tbl";

note("Scenario 6: repset row_filter mismatch");
# CREATE TABLE runs with DDL replication ON (unlike the table-membership
# case above), specifically so it reaches n2 -- but autoddl capture
# (spock_autoddl.c) auto-adds a newly created table to 'default' on BOTH
# nodes as part of applying that same DDL, with no filter on either side.
# An explicit repset_add_table() on n1 here would just collide with that
# auto-membership (duplicate key on replication_set_table_pkey) -- so skip
# it and let auto-membership do the (filter-less, matching) add on n1;
# the wait loop below confirms n2 got the same auto-add.  The actual
# mismatch is then made by remove+re-add *on n2 only*, DDL replication off.
system_or_bail "$pg_bin/psql", '-p', $node_ports->[0], '-d', $dbname, '-c',
    "CREATE TABLE pn_filter_tbl (id int PRIMARY KEY, region text)";
for (1 .. 15) {
    my $present = scalar_query(2,
        "SELECT COUNT(*) FROM spock.replication_set_table rts" .
        " JOIN spock.replication_set rs ON rts.set_id = rs.set_id" .
        " WHERE rs.set_name = 'default' AND rts.set_reloid::regclass::text = 'pn_filter_tbl'");
    last if defined $present && $present eq '1';
    sleep(1);
}
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "SET spock.enable_ddl_replication = off; " .
    "SELECT spock.repset_remove_table('default', 'pn_filter_tbl')";
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "SET spock.enable_ddl_replication = off; " .
    "SELECT spock.repset_add_table('default', 'pn_filter_tbl', synchronize_data := false, " .
    "row_filter := 'id > 0')";

my $dir6b = fresh_datadir();
my $ls_19997 = log_size();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $dir6b,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 107) . " dbname=$dbname"),
   '--bidirectional rejects a repset row_filter mismatch');
ok(log_tail_has(qr/replication set "default" differs between the source and peer "n2"/, $ls_19997),
   "--bidirectional rejects a repset row_filter mismatch: rejected for the expected reason");
remove_tree($dir6b) if -d $dir6b;

system_or_bail "$pg_bin/psql", '-p', $node_ports->[0], '-d', $dbname, '-c',
    "DROP TABLE pn_filter_tbl";
for (1 .. 15) {
    my $gone = scalar_query(2, "SELECT to_regclass('pn_filter_tbl') IS NULL");
    last if defined $gone && $gone eq 't';
    sleep(1);
}

note("Scenario 6: repset sequence-membership mismatch");
system_or_bail "$pg_bin/psql", '-p', $node_ports->[1], '-d', $dbname, '-c',
    "SET spock.enable_ddl_replication = off; CREATE SEQUENCE pn_extra_seq";
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "SET spock.enable_ddl_replication = off; " .
    "SELECT spock.repset_add_seq('default', 'pn_extra_seq')";

my $dir6c = fresh_datadir();
my $ls_21267 = log_size();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $dir6c,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 108) . " dbname=$dbname"),
   '--bidirectional rejects a repset sequence-membership mismatch');
ok(log_tail_has(qr/replication set "default" differs between the source and peer "n2"/, $ls_21267),
   "--bidirectional rejects a repset sequence-membership mismatch: rejected for the expected reason");
remove_tree($dir6c) if -d $dir6c;

system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "SET spock.enable_ddl_replication = off; " .
    "SELECT spock.repset_remove_seq('default', 'pn_extra_seq')";
system_or_bail "$pg_bin/psql", '-p', $node_ports->[1], '-d', $dbname, '-c',
    "SET spock.enable_ddl_replication = off; DROP SEQUENCE pn_extra_seq";
wait_for_n1_drained();
# wait_for_n1_drained() only confirms LSN lag has drained, not that
# sub_show_status() itself has settled -- the DROP SEQUENCE/repset_remove_seq
# cycle just above can leave a brief window where a worker is still
# restarting from the DDL and check_mesh_edges() sees a transient non-
# 'replicating' status on one side, which would spuriously fail Scenario 7's
# very first join for a reason that has nothing to do with idempotency.
# Confirmed happening in practice once -- wait for both directions to be
# genuinely settled before relying on the mesh being healthy.
wait_for_sub_status(1, 'sub_n1_n2', 'replicating', 30)
    or BAIL_OUT('mesh did not restabilize after Scenario 6 cleanup');
wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 30)
    or BAIL_OUT('mesh did not restabilize after Scenario 6 cleanup');

# =============================================================================
# Scenario 7: idempotent double-invocation.  One real join, left live (no
# --cleanup), then a second attempt reusing the same --subscriber-name "n3"
# against a fresh, empty pgdata.  Whichever check trips it, the join must
# fail rather than leave a duplicate "n3" node or disturb the first n3.
# =============================================================================
note("Scenario 7: idempotent double-invocation");
my $n3a_datadir = fresh_datadir();
my $n3a_port    = $node_ports->[1] + 150;
my $n3a_dsn     = "host=$host port=$n3a_port dbname=$dbname"
                . " user=$db_user password=$db_password";
my $n3a_conf    = '/tmp/tmp_spock_node_2_postgresql.conf.override.n3a';
open my $conf_fh_a, '>', $n3a_conf or die "Cannot write $n3a_conf: $!";
print $conf_fh_a "shared_buffers=1GB\n";
print $conf_fh_a "shared_preload_libraries='spock'\n";
print $conf_fh_a output_plugin_libraries_conf($pg_bin);
print $conf_fh_a "wal_level=logical\n";
print $conf_fh_a "spock.enable_ddl_replication=on\n";
print $conf_fh_a "spock.include_ddl_repset=on\n";
print $conf_fh_a "spock.allow_ddl_from_functions=on\n";
print $conf_fh_a "spock.exception_behaviour=sub_disable\n";
print $conf_fh_a "spock.conflict_resolution=last_update_wins\n";
print $conf_fh_a "track_commit_timestamp=on\n";
print $conf_fh_a "spock.exception_replay_queue_size='1MB'\n";
print $conf_fh_a "spock.enable_spill=on\n";
print $conf_fh_a "port=$n3a_port\n";
print $conf_fh_a "listen_addresses='*'\n";
print $conf_fh_a "logging_collector=on\n";
print $conf_fh_a "log_directory='" . $config->{log_dir} . "'\n";
print $conf_fh_a "log_filename='00${n3a_port}.log'\n";
close $conf_fh_a;

# --drop-slot-if-exists: a leftover source slot of the same name is refused
# without the flag and replaced with it.  A physical slot stands in for the
# leftover: the tool matches on name only, and it does not count toward the
# outbound-lag precondition.
my $src_slot = scalar_query(1,
    "SELECT spock.spock_gen_slot_name('$dbname', 'n1', 'sub_n3_n1')");
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
    "SELECT pg_create_physical_replication_slot('$src_slot')";
wait_for_n1_drained();

my @n3a_join = (
    $SCS_BIN,
    '--bidirectional',
    '--pgdata',            $n3a_datadir,
    '--subscriber-name',   'n3',
    '--provider-dsn',      $n1_dsn,
    '--subscriber-dsn',    $n3a_dsn,
    '--postgresql-conf',   $n3a_conf,
);

$before = log_size();
ok(!system_maybe(@n3a_join),
   'a leftover source slot is refused without --drop-slot-if-exists');
ok(log_tail_has(qr/replication slot "\Q$src_slot\E" already exists/, $before),
   'the refusal names the existing slot');
is(scalar_query(1, "SELECT slot_type FROM pg_replication_slots " .
                   "WHERE slot_name = '$src_slot'"),
   'physical', 'the leftover slot is untouched');

command_ok(
    [ @n3a_join, '--drop-slot-if-exists' ],
    'first --bidirectional join (replacing a leftover slot with --drop-slot-if-exists) exits 0'
);
is(scalar_query(1, "SELECT slot_type FROM pg_replication_slots " .
                   "WHERE slot_name = '$src_slot'"),
   'logical', 'the leftover slot was replaced by the join\'s logical slot');
ok(wait_for_pg_ready($host, $n3a_port, $pg_bin, 30), 'n3a postgres is running');

my $n3b_datadir = fresh_datadir();
my $n3b_port    = $node_ports->[1] + 151;
my $n3b_dsn     = "host=$host port=$n3b_port dbname=$dbname"
                . " user=$db_user password=$db_password";

# n3a's own postgres is still running on $n3a_port -- reusing $n3a_conf here
# (which hardcodes that port) would make n3b's postgres either fail to bind
# it (n3a already holds it) or, if it somehow started anyway, listen on a
# port --subscriber-dsn never points at, so --bidirectional's own
# wait_postmaster_connection() polls a port nothing answers on forever.
# n3b needs its own override, identical to n3a's but for its own port.
my $n3b_conf = '/tmp/tmp_spock_node_2_postgresql.conf.override.n3b';
open my $conf_fh_b, '>', $n3b_conf or die "Cannot write $n3b_conf: $!";
print $conf_fh_b "shared_buffers=1GB\n";
print $conf_fh_b "shared_preload_libraries='spock'\n";
print $conf_fh_b output_plugin_libraries_conf($pg_bin);
print $conf_fh_b "wal_level=logical\n";
print $conf_fh_b "spock.enable_ddl_replication=on\n";
print $conf_fh_b "spock.include_ddl_repset=on\n";
print $conf_fh_b "spock.allow_ddl_from_functions=on\n";
print $conf_fh_b "spock.exception_behaviour=sub_disable\n";
print $conf_fh_b "spock.conflict_resolution=last_update_wins\n";
print $conf_fh_b "track_commit_timestamp=on\n";
print $conf_fh_b "spock.exception_replay_queue_size='1MB'\n";
print $conf_fh_b "spock.enable_spill=on\n";
print $conf_fh_b "port=$n3b_port\n";
print $conf_fh_b "listen_addresses='*'\n";
print $conf_fh_b "logging_collector=on\n";
print $conf_fh_b "log_directory='" . $config->{log_dir} . "'\n";
print $conf_fh_b "log_filename='00${n3b_port}.log'\n";
close $conf_fh_b;

ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $n3b_datadir,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    $n3b_dsn,
      '--postgresql-conf',   $n3b_conf),
   'second --bidirectional join reusing the subscriber name "n3" is rejected');
remove_tree($n3b_datadir) if -d $n3b_datadir;
unlink($n3b_conf) if -f $n3b_conf;

# --drop-slot-if-exists must not destroy the live slot of the completed join.
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $n3b_datadir,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=$n3b_port dbname=$dbname",
      '--drop-slot-if-exists'),
   'a repeat join with --drop-slot-if-exists is also rejected');
is(scalar_query(1, "SELECT COUNT(*) FROM pg_replication_slots " .
                   "WHERE slot_name = '$src_slot' AND active"),
   '1', 'the live source slot is still present and active');
remove_tree($n3b_datadir) if -d $n3b_datadir;

is(psql_capture('-p', $n3a_port, '-d', $dbname, '-t', '-A',
    '-c', "SELECT status FROM spock.sub_show_status('sub_n3_n1')"),
    'replicating', "the first n3's own subscription to the source is still replicating");

my $node_name_count = scalar_query(1,
    "SELECT COUNT(*) FROM spock.node WHERE node_name = 'n3'");
is($node_name_count, '1', 'no duplicate "n3" node row was left behind on the source');

ok(teardown_joined_node($n3a_port, 'n3', $n3a_datadir, $node_ports->[0], $node_ports->[1]),
   q(the first join's node is taken out of the cluster));
unlink($n3a_conf) if -f $n3a_conf;
remove_tree($n3a_datadir) if -d $n3a_datadir;

wait_for_sub_status(1, 'sub_n1_n2', 'replicating', 30)
    or BAIL_OUT('mesh did not restabilize after Scenario 7 cleanup');
wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 30)
    or BAIL_OUT('mesh did not restabilize after Scenario 7 cleanup');
wait_for_n1_drained();

# =============================================================================
# Scenario 8: an enabled native (non-spock) logical subscription on the
# source is rejected before anything is created.
# =============================================================================
note("Scenario 8: enabled native logical subscription on the source");
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "CREATE PUBLICATION pn_native_pub";
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
    "CREATE SUBSCRIPTION pn_native_sub CONNECTION '$n2_dsn' " .
    "PUBLICATION pn_native_pub WITH (copy_data = false)";
wait_for_n1_drained();

$before = log_size();
my $dir8 = fresh_datadir();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $dir8,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 160) . " dbname=$dbname"),
   '--bidirectional rejects an enabled native subscription on the source');
ok(log_tail_has(qr/no enabled native \(non-spock\) logical subscriptions.*pn_native_sub/s, $before),
   'rejection names the native subscription');
is(scalar_query(1, "SELECT COUNT(*) FROM pg_replication_slots WHERE slot_name LIKE 'spk_%n3%'"),
   '0', 'no source slot was created');
ok(!-e "${dir8}.spock_bidir_pending.json", 'no pending-cleanup sidecar was created');
remove_tree($dir8) if -d $dir8;

system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
    "DROP SUBSCRIPTION pn_native_sub";
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "DROP PUBLICATION pn_native_pub";
wait_for_n1_drained();

# =============================================================================
# Scenario 9: a peer whose recorded DSN reaches a differently named node is
# rejected as an identity mismatch.  n1's record of n2's DSN is pointed at n1
# itself, so the node reached as "n2" identifies itself as "n1".
# =============================================================================
note("Scenario 9: peer identity mismatch");
my $n2_if_dsn_sql = "SELECT if_dsn FROM spock.node_interface WHERE if_nodeid = " .
    "(SELECT node_id FROM spock.node WHERE node_name = 'n2')";
my $orig_n2_dsn = psql_capture('-p', $node_ports->[0], '-d', $dbname, '-t', '-A',
                               '-c', $n2_if_dsn_sql);
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
    "UPDATE spock.node_interface SET if_dsn = \$\$$n1_dsn\$\$ " .
    "WHERE if_nodeid = (SELECT node_id FROM spock.node WHERE node_name = 'n2')";

$before = log_size();
my $dir9 = fresh_datadir();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $dir9,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 161) . " dbname=$dbname"),
   '--bidirectional rejects a peer DSN that reaches a differently named node');
ok(log_tail_has(qr/identifies itself as "n1" once connected/, $before),
   'rejection reports the node-name/identity mismatch');
is(scalar_query(1, "SELECT COUNT(*) FROM pg_replication_slots WHERE slot_name LIKE 'spk_%n3%'"),
   '0', 'no source slot was created');
remove_tree($dir9) if -d $dir9;

system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
    "UPDATE spock.node_interface SET if_dsn = \$\$$orig_n2_dsn\$\$ " .
    "WHERE if_nodeid = (SELECT node_id FROM spock.node WHERE node_name = 'n2')";
is(psql_capture('-p', $node_ports->[0], '-d', $dbname, '-t', '-A', '-c', $n2_if_dsn_sql),
   $orig_n2_dsn, "n2's recorded DSN is restored on n1");

# =============================================================================
# Scenario 9b: a peer reached with a role that is not a superuser.  The join
# reads pg_replication_origin_status and creates slots on the peers, so it
# must stop before the first side effect instead of failing during the
# cutover.  n1's record of n2's DSN is pointed at a plain login role.
# =============================================================================
note("Scenario 9b: peer reached as a non-superuser");
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "CREATE ROLE pn_nosuper LOGIN PASSWORD 'pn_nosuper_pw'";
my $nosuper_dsn = "host=$host port=" . $node_ports->[1] .
    " dbname=$dbname user=pn_nosuper password=pn_nosuper_pw";
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
    "UPDATE spock.node_interface SET if_dsn = \$\$$nosuper_dsn\$\$ " .
    "WHERE if_nodeid = (SELECT node_id FROM spock.node WHERE node_name = 'n2')";

$before = log_size();
my $dir9b = fresh_datadir();
my $slots9b = slot_count();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $dir9b,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 164) . " dbname=$dbname"),
   '--bidirectional rejects a peer reached as a non-superuser');
ok(log_tail_has(qr/role "pn_nosuper" on "n2" is not a superuser/, $before),
   'rejection names the role and the peer');
assert_no_side_effects($dir9b, $slots9b, 'non-superuser peer');

system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
    "UPDATE spock.node_interface SET if_dsn = \$\$$orig_n2_dsn\$\$ " .
    "WHERE if_nodeid = (SELECT node_id FROM spock.node WHERE node_name = 'n2')";
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "DROP ROLE pn_nosuper";
remove_tree($dir9b) if -d $dir9b;

# =============================================================================
# Scenario 10: a user object depending on the spock extension is rejected by
# the DROP EXTENSION guard instead of being dropped by CASCADE.  The pre-flight
# phase runs the same guard against the source's catalogs, which are identical
# to what the copy will hold, so the join stops before any slot or backup.
# =============================================================================
note("Scenario 10: user view depending on the spock extension");
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
    "SET spock.enable_ddl_replication = off; " .
    "CREATE VIEW pn_dep_view AS SELECT node_id FROM spock.node";
wait_for_n1_drained();

my $dir10 = fresh_datadir();
my $n3c_port = $node_ports->[1] + 162;
my $n3c_dsn  = "host=$host port=$n3c_port dbname=$dbname"
             . " user=$db_user password=$db_password";
my $n3c_conf = '/tmp/tmp_spock_node_2_postgresql.conf.override.n3c';
open my $conf_fh_c, '>', $n3c_conf or die "Cannot write $n3c_conf: $!";
print $conf_fh_c "shared_preload_libraries='spock'\n";
print $conf_fh_c output_plugin_libraries_conf($pg_bin);
print $conf_fh_c "wal_level=logical\n";
print $conf_fh_c "track_commit_timestamp=on\n";
print $conf_fh_c "port=$n3c_port\n";
print $conf_fh_c "listen_addresses='*'\n";
close $conf_fh_c;

$before = log_size();
my $slots10 = slot_count();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $dir10,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    $n3c_dsn,
      '--postgresql-conf',   $n3c_conf),
   '--bidirectional rejects a user view depending on the spock extension');
ok(log_tail_has(qr/cannot drop the spock extension.*pn_dep_view/s, $before),
   'rejection names the dependent view');
assert_no_side_effects($dir10, $slots10, 'dependent view');

system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
    "SET spock.enable_ddl_replication = off; DROP VIEW pn_dep_view";
remove_tree($dir10) if -d $dir10;

# =============================================================================
# Scenario 11: the new node's own configuration lacks track_commit_timestamp.
# The base backup inherits "on" from the source; the override turns it off, so
# the join must stop once the overrides are applied.
# =============================================================================
note("Scenario 11: track_commit_timestamp off in the new node's configuration");
my $dir11 = fresh_datadir();
my $n3c_auto = '/tmp/tmp_spock_node_2_postgresql.auto.conf.override.n3c';
open my $auto_fh, '>', $n3c_auto or die "Cannot write $n3c_auto: $!";
print $auto_fh "track_commit_timestamp=off\n";
close $auto_fh;

$before = log_size();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',              $dir11,
      '--subscriber-name',     'n3',
      '--provider-dsn',        $n1_dsn,
      '--subscriber-dsn',      $n3c_dsn,
      '--postgresql-conf',     $n3c_conf,
      '--postgresql-auto-conf', $n3c_auto),
   '--bidirectional rejects a new node configured with track_commit_timestamp=off');
ok(log_tail_has(qr/track_commit_timestamp is "off" in the configuration of/, $before),
   'rejection names track_commit_timestamp');

command_ok(
    [ $SCS_BIN, '--bidirectional', '--cleanup', '--pgdata', $dir11 ],
    '--cleanup removes the rejected join\'s state'
);
is(scalar_query(1, "SELECT COUNT(*) FROM pg_replication_slots WHERE slot_name LIKE 'spk_%n3%'"),
   '0', 'no source slot remains after cleanup');
remove_tree($dir11) if -d $dir11;
unlink($n3c_auto) if -f $n3c_auto;
unlink($n3c_conf) if -f $n3c_conf;

# =============================================================================
# Scenarios 12-16: rejections by the pre-flight phase.  Each is something that
# used to surface only after the base backup (or never until the node was
# already half built); each must now stop the join before any slot, sidecar or
# data-directory content exists.
# =============================================================================

# Scenario 12: the new node's name collides with a node of the mesh.
note("Scenario 12: subscriber name already used by a mesh node");
my $dir12 = fresh_datadir();
$before = log_size();
my $slots12 = slot_count();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $dir12,
      '--subscriber-name',   'n2',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 163) . " dbname=$dbname"),
   '--bidirectional rejects a subscriber name used by a mesh node');
ok(log_tail_has(qr/subscriber name "n2" is already used by a node/, $before),
   'rejection names the colliding node');
assert_no_side_effects($dir12, $slots12, 'name collision');
remove_tree($dir12) if -d $dir12;

# Scenario 13: the slot the join would create on a peer already exists there.
note("Scenario 13: peer slot already exists");
my $peer_slot = psql_capture('-p', $node_ports->[0], '-d', $dbname, '-t', '-A', '-c',
    "SELECT spock.spock_gen_slot_name('$dbname', 'n2', 'sub_n3_n2')");
ok($peer_slot =~ /^spk_/, "computed the peer slot name ($peer_slot)");
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "SELECT pg_create_logical_replication_slot('$peer_slot', 'spock_output')";
wait_for_n1_drained();

my $dir13 = fresh_datadir();
$before = log_size();
my $slots13 = slot_count();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $dir13,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 164) . " dbname=$dbname"),
   '--bidirectional rejects a peer slot that already exists');
ok(log_tail_has(qr/replication slot "\Q$peer_slot\E" already exists on "n2"/, $before),
   'rejection names the slot and the peer');
assert_no_side_effects($dir13, $slots13, 'existing peer slot');
remove_tree($dir13) if -d $dir13;
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "SELECT pg_drop_replication_slot('$peer_slot')";

# Scenario 14: a reverse subscription from an earlier attempt is still on a peer.
note("Scenario 14: leftover reverse subscription on a peer");
# sub_create() insists on the DSN n2 already has recorded for n1.
my $n1_if_dsn = psql_capture('-p', $node_ports->[1], '-d', $dbname, '-t', '-A', '-c',
    "SELECT if_dsn FROM spock.node_interface WHERE if_nodeid = " .
    "(SELECT node_id FROM spock.node WHERE node_name = 'n1')");
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "SELECT spock.sub_create(subscription_name := 'sub_n2_n3', " .
    "provider_dsn := \$\$$n1_if_dsn\$\$, synchronize_structure := false, " .
    "synchronize_data := false, enabled := false)";
my $dir14 = fresh_datadir();
$before = log_size();
my $slots14 = slot_count();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $dir14,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 165) . " dbname=$dbname"),
   '--bidirectional rejects a leftover reverse subscription on a peer');
ok(log_tail_has(qr/subscription "sub_n2_n3" already exists on "n2"/, $before),
   'rejection names the subscription and the peer');
assert_no_side_effects($dir14, $slots14, 'leftover reverse subscription');
remove_tree($dir14) if -d $dir14;
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "SELECT spock.sub_drop('sub_n2_n3')";
wait_for_n1_drained();

# Scenario 15: a server is already listening at --subscriber-dsn (here
# the peer itself), so it cannot be the address of the not-yet-existing node.
note("Scenario 15: --subscriber-dsn already reachable");
my $dir15 = fresh_datadir();
$before = log_size();
my $slots15 = slot_count();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $dir15,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    $n2_dsn),
   '--bidirectional rejects a --subscriber-dsn where a server is listening');
ok(log_tail_has(qr/a server is already listening at --subscriber-dsn/, $before),
   'rejection explains the DSN must be the new node\'s');
assert_no_side_effects($dir15, $slots15, 'subscriber DSN in use');
remove_tree($dir15) if -d $dir15;

# The same, but the server would refuse our login (unknown role).  It is
# still a server in the way, which only a ping, not a real connection, sees.
wait_for_n1_drained();
my $dir15b = fresh_datadir();
$before = log_size();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $dir15b,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=$node_ports->[1] dbname=$dbname"
                           . " user=pn_no_such_role password=wrong"),
   '--bidirectional rejects a --subscriber-dsn whose server would refuse the login');
ok(log_tail_has(qr/a server is already listening at --subscriber-dsn/, $before),
   'a refused login still counts as a server listening');
assert_no_side_effects($dir15b, $slots15, 'subscriber DSN in use, login refused');
remove_tree($dir15b) if -d $dir15b;

# Scenario 15c: a source that is being written to must not trip the outbound
# drain check.  Every outbound slot is always a little behind the end of WAL
# while writes continue, so a check that compares slots with the live WAL
# position rejects such a source nearly every time (measured: 2494 of 2500
# samples at ten small inserts a second).  The join is pointed at a live server
# as --subscriber-dsn so that it stops right after the pre-flight checks; what
# matters is that the stop is for that reason and not for the drain check.
note("Scenario 15c: outbound drain check under steady writes on the source");
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
    "CREATE TABLE pn_steady_load (id serial PRIMARY KEY, v text)";
wait_for_n1_drained();

my $writer = fork();
die "fork failed: $!" unless defined $writer;
if ($writer == 0) {
    exec("$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
         "DO \$\$ BEGIN FOR i IN 1..200 LOOP " .
         "INSERT INTO pn_steady_load(v) VALUES (md5(i::text)); COMMIT; " .
         "PERFORM pg_sleep(0.1); END LOOP; END \$\$;")
        or die "exec failed: $!";
}
sleep(2);    # let the writer get going

my $dir15c = fresh_datadir();
$before = log_size();
my $slots15c = slot_count();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $dir15c,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    $n2_dsn),
   'the join stops at the pre-flight checks while the source is under write load');
ok(log_tail_has(qr/a server is already listening at --subscriber-dsn/, $before),
   'it got past the outbound drain check and stopped at the --subscriber-dsn check');
ok(!log_tail_has(qr/unreplicated changes pending/, $before),
   'steady writes did not make the outbound drain check reject the source');
assert_no_side_effects($dir15c, $slots15c, 'drain check under load');
remove_tree($dir15c) if -d $dir15c;

waitpid($writer, 0);
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
    "DROP TABLE pn_steady_load";
wait_for_n1_drained();

# Scenario 16: a peer with no free replication slot.  max_replication_slots is
# lowered to exactly the number of slots in use (a restart is needed), so the
# one slot the join must create there cannot exist.
note("Scenario 16: peer without a free replication slot");
my $n2_slots = psql_capture('-p', $node_ports->[1], '-d', $dbname, '-t', '-A', '-c',
                            "SELECT count(*) FROM pg_replication_slots");
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "ALTER SYSTEM SET max_replication_slots = $n2_slots";
system_or_bail "$pg_bin/pg_ctl", 'restart', '-w', '-D', $n2_datadir, '-m', 'fast',
    '-l', "$config->{log_dir}/n2_scenario16_restart.log";
ok(wait_for_pg_ready($host, $node_ports->[1], $pg_bin, 30), 'n2 restarted with a full slot table')
    or BAIL_OUT('cannot continue without n2 back up');
ok(wait_for_sub_status(1, 'sub_n1_n2', 'replicating', 60)
   && wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 60),
   'the n1 <-> n2 subscriptions are replicating again')
    or BAIL_OUT('mesh did not recover after the n2 restart');
wait_for_n1_drained();

my $dir16 = fresh_datadir();
$before = log_size();
my $slots16 = slot_count();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $dir16,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 166) . " dbname=$dbname"),
   '--bidirectional rejects a peer with no free replication slot');
ok(log_tail_has(qr/"n2" has 0 free replication slot\(s\) but the join needs 1/, $before),
   'rejection names the peer and max_replication_slots');
assert_no_side_effects($dir16, $slots16, 'full peer slot table');
remove_tree($dir16) if -d $dir16;

system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "ALTER SYSTEM RESET max_replication_slots";
system_or_bail "$pg_bin/pg_ctl", 'restart', '-w', '-D', $n2_datadir, '-m', 'fast',
    '-l', "$config->{log_dir}/n2_scenario16_restore.log";
ok(wait_for_pg_ready($host, $node_ports->[1], $pg_bin, 30), 'n2 restarted with its normal slot limit')
    or BAIL_OUT('cannot continue without n2 back up');
ok(wait_for_sub_status(1, 'sub_n1_n2', 'replicating', 60)
   && wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 60),
   'the n1 <-> n2 subscriptions are replicating again')
    or BAIL_OUT('mesh did not recover after the n2 restart');
wait_for_n1_drained();

# Scenario 17: not enough free disk space for the base backup, and the
# dedicated option that turns that check off.  Needs a small filesystem, which
# is only built here on macOS (hdiutil RAM disk), so elsewhere the scenario is
# skipped loudly rather than passing with fewer tests.
note("Scenario 17: free disk space for the base backup");
SKIP: {
    skip "needs a small RAM disk, built with hdiutil on macOS only", 13
        unless $^O eq 'darwin' && -x '/usr/bin/hdiutil';

    my $ramdev = `hdiutil attach -nomount ram://65536 2>/dev/null`;
    $ramdev =~ s/\s+//g;
    skip "could not create a RAM disk", 13 unless $ramdev =~ m{^/dev/disk\d+$};
    my $mnt = '/tmp/spock_pn_tiny_mnt';
    mkdir $mnt unless -d $mnt;
    if (system("newfs_hfs -v spocktiny $ramdev >/dev/null 2>&1") != 0
        || system("diskutil mount -mountPoint $mnt $ramdev >/dev/null 2>&1") != 0)
    {
        system("hdiutil detach $ramdev >/dev/null 2>&1");
        skip "could not format and mount the RAM disk", 13;
    }

    my $dir17 = "$mnt/n3";
    $before = log_size();
    my $slots17 = slot_count();
    ok(!system_maybe($SCS_BIN,
          '--bidirectional',
          '--pgdata',            $dir17,
          '--subscriber-name',   'n3',
          '--provider-dsn',      $n1_dsn,
          '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 167) . " dbname=$dbname"),
       '--bidirectional rejects a target filesystem too small for the backup');
    ok(log_tail_has(qr/not enough free disk space for the base backup.*--skip-disk-space-check/s, $before),
       'rejection reports the shortfall and names --skip-disk-space-check');
    assert_no_side_effects($dir17, $slots17, 'too little disk space');

    # A relative --pgdata that does not exist yet used to skip the check
    # silently (no directory part to walk up to).
    {
        use Cwd qw(getcwd);
        my $cwd = getcwd();
        chdir($mnt) or BAIL_OUT("cannot chdir to $mnt");
        $before = log_size();
        my $slots17r = slot_count();
        ok(!system_maybe($SCS_BIN,
              '--bidirectional',
              '--pgdata',            'n3rel',
              '--subscriber-name',   'n3',
              '--provider-dsn',      $n1_dsn,
              '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 167) . " dbname=$dbname"),
           'a relative --pgdata on a too-small filesystem is rejected');
        ok(log_tail_has(qr/not enough free disk space for the base backup/, $before),
           'the relative path was measured, not skipped');
        assert_no_side_effects("$mnt/n3rel", $slots17r, 'relative --pgdata, too little disk space');
        chdir($cwd);
    }

    # With the check off the join gets as far as the copy and then runs out of
    # space; what matters is that the estimate no longer stops it first.
    $before = log_size();
    ok(!system_maybe($SCS_BIN,
          '--bidirectional',
          '--skip-disk-space-check',
          '--pgdata',            $dir17,
          '--subscriber-name',   'n3',
          '--provider-dsn',      $n1_dsn,
          '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 167) . " dbname=$dbname"),
       'with --skip-disk-space-check the join proceeds to the copy and fails there');
    ok(!log_tail_has(qr/not enough free disk space/, $before),
       'the disk-space estimate was not applied');

    command_ok(
        [ $SCS_BIN, '--bidirectional', '--cleanup', '--pgdata', $dir17 ],
        '--cleanup removes the failed copy\'s state'
    );
    system("diskutil unmount force $mnt >/dev/null 2>&1; hdiutil detach $ramdev >/dev/null 2>&1");
}

# Scenario 18: the source needs a free slot for the base backup's temporary
# physical slot as well as for the logical source slot.  With exactly one free
# the join must be rejected up front; --extra-basebackup-args '--no-slot' removes
# the need for the second one.
note("Scenario 18: source slot for the base backup");
my $n1_slots = psql_capture('-p', $node_ports->[0], '-d', $dbname, '-t', '-A', '-c',
                            "SELECT count(*) FROM pg_replication_slots");
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
    "ALTER SYSTEM SET max_replication_slots = " . ($n1_slots + 1);
system_or_bail "$pg_bin/pg_ctl", 'restart', '-w', '-D', $n1_datadir, '-m', 'fast',
    '-l', "$config->{log_dir}/n1_scenario18_restart.log";
ok(wait_for_pg_ready($host, $node_ports->[0], $pg_bin, 30), 'n1 restarted with one free slot')
    or BAIL_OUT('cannot continue without n1 back up');
ok(wait_for_sub_status(1, 'sub_n1_n2', 'replicating', 60)
   && wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 60),
   'the n1 <-> n2 subscriptions are replicating again')
    or BAIL_OUT('mesh did not recover after the n1 restart');
wait_for_n1_drained();

my $dir18 = fresh_datadir();
$before = log_size();
my $slots18 = slot_count();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $dir18,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 168) . " dbname=$dbname"),
   '--bidirectional rejects a source that cannot also hold the backup slot');
ok(log_tail_has(qr/"source" has 1 free replication slot\(s\) but the join needs 2/, $before),
   'rejection names the source and the two slots needed');
assert_no_side_effects($dir18, $slots18, 'source without a backup slot');

$before = log_size();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--extra-basebackup-args', '--no-slot',
      '--pgdata',            $dir18,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 168) . " dbname=$dbname"),
   'with --no-slot the slot check passes and a later check rejects the join');
ok(!log_tail_has(qr/free replication slot\(s\)/, $before),
   'one free slot is enough once the backup uses no slot of its own');
assert_no_side_effects($dir18, $slots18, 'source with --no-slot');
remove_tree($dir18) if -d $dir18;

system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
    "ALTER SYSTEM RESET max_replication_slots";
system_or_bail "$pg_bin/pg_ctl", 'restart', '-w', '-D', $n1_datadir, '-m', 'fast',
    '-l', "$config->{log_dir}/n1_scenario18_restore.log";
ok(wait_for_pg_ready($host, $node_ports->[0], $pg_bin, 30), 'n1 restarted with its normal slot limit')
    or BAIL_OUT('cannot continue without n1 back up');
ok(wait_for_sub_status(1, 'sub_n1_n2', 'replicating', 60)
   && wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 60),
   'the n1 <-> n2 subscriptions are replicating again')
    or BAIL_OUT('mesh did not recover after the n1 restart');
wait_for_n1_drained();

# Scenario 19: a slot left on the source by an earlier attempt.  Without
# --drop-slot-if-exists the join is rejected up front.  With it, the stale
# slot (inactive, never advancing) must not be mistaken for unreplicated work
# by the drain wait: the run gets past it, and is stopped later by the port
# check because no port override is given.
note("Scenario 19: stale source slot and --drop-slot-if-exists");
my $stale = psql_capture('-p', $node_ports->[0], '-d', $dbname, '-t', '-A', '-c',
                         "SELECT spock.spock_gen_slot_name('$dbname', 'n1', 'sub_n3_n1')");
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
    "SELECT pg_create_logical_replication_slot('$stale', 'spock_output')";
my $dir19 = fresh_datadir();
$before = log_size();
my $slots19 = slot_count();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $dir19,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 169) . " dbname=$dbname"),
   '--bidirectional rejects a stale source slot');
ok(log_tail_has(qr/replication slot "\Q$stale\E" already exists on the source.*--drop-slot-if-exists/s, $before),
   'rejection names the slot and --drop-slot-if-exists');
assert_no_side_effects($dir19, $slots19, 'stale source slot');

$before = log_size();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--drop-slot-if-exists',
      '--pgdata',            $dir19,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 169) . " dbname=$dbname"),
   'with --drop-slot-if-exists the join is stopped by a later check');
ok(!log_tail_has(qr/unreplicated changes pending/, $before),
   'the stale slot was not counted as unreplicated work');
ok(log_tail_has(qr/--subscriber-dsn uses port \d+ but the new node would listen/, $before),
   'the run got past the drain wait to the new-node port check');
assert_no_side_effects($dir19, $slots19, 'stale source slot with --drop-slot-if-exists');
remove_tree($dir19) if -d $dir19;
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
    "SELECT pg_drop_replication_slot('$stale')";

# Scenario 20: what the new node will be allowed to do.  It starts from a copy
# of the source's configuration (plus the override files), and needs a slot
# and a WAL sender for each existing node, and must listen on the port of
# --subscriber-dsn.  These only fail after promotion if not checked now.
note("Scenario 20: the new node's own configuration");
my $dsn_port20 = $node_ports->[1] + 170;
my @checks20 = (
    [ 'max_replication_slots = 1',
      qr/would get max_replication_slots = 1 but needs 2/ ],
    [ 'max_wal_senders = 1',
      qr/would get max_wal_senders = 1 but needs 2/ ],
    [ 'port = ' . ($dsn_port20 + 1),
      qr/--subscriber-dsn uses port $dsn_port20 but the new node would listen on port ${\($dsn_port20 + 1)}/ ],
);
my $c20 = 0;
for my $chk (@checks20) {
    $c20++;
    my ($line, $re) = @$chk;
    my $conf = "/tmp/tmp_spock_pn_conf_$c20.conf";
    open(my $cf, '>', $conf) or BAIL_OUT("cannot write $conf");
    print $cf "$line\n";
    close $cf;

    my $dir20 = fresh_datadir();
    $before = log_size();
    my $slots20 = slot_count();
    ok(!system_maybe($SCS_BIN,
          '--bidirectional',
          '--postgresql-auto-conf', $conf,
          '--pgdata',            $dir20,
          '--subscriber-name',   'n3',
          '--provider-dsn',      $n1_dsn,
          '--subscriber-dsn',    "host=$host port=$dsn_port20 dbname=$dbname"),
       "--bidirectional rejects a new-node configuration with \"$line\"");
    ok(log_tail_has($re, $before), "rejection explains \"$line\"");
    assert_no_side_effects($dir20, $slots20, "new-node config \"$line\"");
    remove_tree($dir20) if -d $dir20;
    unlink $conf;
}

sub log_tail_capture {
    my ($pattern, $since_bytes) = @_;
    open(my $fh, '<', $log_file) or return;
    seek($fh, $since_bytes, 0);
    local $/;
    my $tail = <$fh> // '';
    close $fh;
    return $tail =~ $pattern ? ($1, $2) : ();
}

# Scenario 21: the free-space check on any platform.  The environment variable
# replaces the measured free space (a test hook, inert unless set), so the
# estimate itself is exercised: it must cover at least the source's database,
# and a filesystem with plenty of room must pass it.
note("Scenario 21: free-space estimate");
my $db_mb = int(psql_capture('-p', $node_ports->[0], '-d', $dbname, '-t', '-A', '-c',
                             "SELECT pg_database_size('$dbname')") / (1024 * 1024));
my $dir21 = fresh_datadir();
$before = log_size();
my $slots21 = slot_count();
{
    local $ENV{SPOCK_CREATE_SUBSCRIBER_TEST_FREE_BYTES} = 1048576;
    ok(!system_maybe($SCS_BIN,
          '--bidirectional',
          '--pgdata',            $dir21,
          '--subscriber-name',   'n3',
          '--provider-dsn',      $n1_dsn,
          '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 171) . " dbname=$dbname"),
       '--bidirectional rejects a filesystem with 1 MB free');
}
my ($avail21, $need21) = log_tail_capture(
    qr/not enough free disk space for the base backup in "[^"]+": (\d+) MB available, about (\d+) MB needed/,
    $before);
is($avail21, 1, 'the shortfall report shows the free space');
ok(defined $need21 && $need21 >= $db_mb,
   "the estimate (" . ($need21 // 'none') . " MB) covers the database ($db_mb MB)");
ok(log_tail_has(qr/--skip-disk-space-check to proceed/, $before),
   'the shortfall report names the way past it');
assert_no_side_effects($dir21, $slots21, 'free-space estimate');

$before = log_size();
{
    local $ENV{SPOCK_CREATE_SUBSCRIBER_TEST_FREE_BYTES} = 1099511627776;
    ok(!system_maybe($SCS_BIN,
          '--bidirectional',
          '--pgdata',            $dir21,
          '--subscriber-name',   'n3',
          '--provider-dsn',      $n1_dsn,
          '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 171) . " dbname=$dbname"),
       'with plenty of free space a later check rejects the join');
}
ok(!log_tail_has(qr/not enough free disk space/, $before),
   'a filesystem with room passes the estimate');
ok(log_tail_has(qr/--subscriber-dsn uses port/, $before),
   'the run got past the free-space check');
remove_tree($dir21) if -d $dir21;

# Scenario 22: a spock node row for the new node's name on a peer.  Creating
# the reverse subscription there would fail after promotion if its address
# differs from the new node's, so it must be rejected before the backup.
note("Scenario 22: leftover node row on a peer");
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "INSERT INTO spock.node (node_id, node_name) VALUES (424242, 'n3')";
my $dir22 = fresh_datadir();
$before = log_size();
my $slots22 = slot_count();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $dir22,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 172) . " dbname=$dbname"),
   '--bidirectional rejects a leftover node row on a peer');
ok(log_tail_has(qr/a spock node named "n3" is already known on "n2"/, $before),
   'rejection names the node and the peer');
assert_no_side_effects($dir22, $slots22, 'leftover node row');
remove_tree($dir22) if -d $dir22;
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "DELETE FROM spock.node WHERE node_id = 424242";

# Scenario 23: a live postmaster in --pgdata.  A standby of the source passes
# the version, system identifier and timeline checks, so the run must refuse it
# for the running server, leave it running and write nothing into it.
note("Scenario 23: live standby in --pgdata");
my $dir23 = fresh_datadir();
my $port23 = $node_ports->[1] + 173;
{
    local $ENV{PGPASSWORD} = $db_password;
    ok(system_maybe("$pg_bin/pg_basebackup", '-D', $dir23, '-d', $n1_dsn,
                    '-X', 'stream', '-R', '-c', 'fast'),
       'base backup of the source taken for the standby');
}
ok(system_maybe("$pg_bin/pg_ctl", '-D', $dir23, '-w', '-o',
                "-p $port23 -c shared_preload_libraries= -c logging_collector=off",
                '-l', '/dev/null', 'start'),
   'the copy runs as a standby');
my $auto_before = `cat '$dir23/postgresql.auto.conf'`;
my $conf23 = '/tmp/tmp_spock_pn_conf_23.conf';
open(my $cf23, '>', $conf23) or BAIL_OUT("cannot write $conf23");
print $cf23 "port = $port23\n";
close $cf23;
$before = log_size();
my $slots23 = slot_count();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--postgresql-auto-conf', $conf23,
      '--pgdata',            $dir23,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=$port23 dbname=$dbname"),
   '--bidirectional rejects a --pgdata with a running standby');
ok(log_tail_has(qr/a postmaster \(pid \d+\) is running from data directory/, $before),
   'rejection names the running postmaster');
ok(system_maybe("$pg_bin/pg_ctl", '-D', $dir23, 'status'),
   'the standby is still running');
is(`cat '$dir23/postgresql.auto.conf'`, $auto_before,
   "the standby's configuration is untouched");
ok(!-e "$dir23/spock_bidirectional_manifest.json" && !-e "$dir23.spock_bidir_pending.json",
   'no manifest or pending record was written');
is(slot_count(), $slots23, 'no slot was created on the source');
system_maybe("$pg_bin/pg_ctl", '-D', $dir23, '-m', 'fast', '-w', 'stop');
remove_tree($dir23) if -d $dir23;
unlink $conf23;

# Scenario 24: nodes whose sessions have different search_paths.  The
# replication-set comparison prints each table as regclass::text, which omits
# the schema when it is on the session's search_path, so a peer whose role has
# another search_path used to print the same table under a different name and
# be refused.  The tool's connections use an empty search_path, so the nodes
# agree and the run gets past the comparison (to the unrelated port check).
note("Scenario 24: different search_path on a peer");
system_or_bail "$pg_bin/psql", '-p', $node_ports->[0], '-d', $dbname, '-c',
    "CREATE TABLE pn_sp_tbl (id int PRIMARY KEY)";
for (1 .. 15) {
    my $present = scalar_query(2,
        "SELECT COUNT(*) FROM spock.replication_set_table rts" .
        " JOIN spock.replication_set rs ON rts.set_id = rs.set_id" .
        " WHERE rs.set_name = 'default' AND rts.set_reloid::regclass::text LIKE '%pn_sp_tbl'");
    last if defined $present && $present eq '1';
    sleep(1);
}
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "SET spock.enable_ddl_replication = off; " .
    "ALTER ROLE $db_user IN DATABASE $dbname SET search_path = pg_catalog";
my $dir24 = fresh_datadir();
$before = log_size();
my $slots24 = slot_count();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $dir24,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 174) . " dbname=$dbname"),
   '--bidirectional rejects the join at a later check');
ok(!log_tail_has(qr/replication set "default" differs between the source and peer/, $before),
   'a peer with another search_path is not reported as having a different replication set');
ok(log_tail_has(qr/--subscriber-dsn uses port/, $before),
   'the run got past the replication-set comparison');
assert_no_side_effects($dir24, $slots24, 'search_path');
remove_tree($dir24) if -d $dir24;
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "SET spock.enable_ddl_replication = off; " .
    "ALTER ROLE $db_user IN DATABASE $dbname RESET search_path";
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
    "DROP TABLE pn_sp_tbl";

# Scenario 25: the same table name in different schemas.  The source has
# sp_a.sp_t and the peer public.sp_t in the "default" set, and the source's role
# has search_path = sp_a.  regclass::text prints both as sp_t when the session's
# search_path says so, so the comparison used to call the two sets equal.  The
# nodes really differ: the join must be refused for the replication set.
note("Scenario 25: same table name, different schemas, on source and peer");
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
    "SET spock.enable_ddl_replication = off; " .
    "CREATE SCHEMA sp_a; CREATE TABLE sp_a.sp_t (id int PRIMARY KEY); " .
    "SELECT spock.repset_add_table('default', 'sp_a.sp_t')";
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "SET spock.enable_ddl_replication = off; " .
    "CREATE TABLE public.sp_t (id int PRIMARY KEY); " .
    "SELECT spock.repset_add_table('default', 'public.sp_t')";
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
    "SET spock.enable_ddl_replication = off; " .
    "ALTER ROLE $db_user IN DATABASE $dbname SET search_path = sp_a";
my $dir25 = fresh_datadir();
$before = log_size();
my $slots25 = slot_count();
ok(!system_maybe($SCS_BIN,
      '--bidirectional',
      '--pgdata',            $dir25,
      '--subscriber-name',   'n3',
      '--provider-dsn',      $n1_dsn,
      '--subscriber-dsn',    "host=$host port=" . ($node_ports->[1] + 175) . " dbname=$dbname"),
   '--bidirectional rejects the join');
ok(log_tail_has(qr/replication set "default" differs between the source and peer/, $before),
   'the same table name in different schemas is a different replication set');
assert_no_side_effects($dir25, $slots25, 'search_path false match');
remove_tree($dir25) if -d $dir25;
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
    "SET spock.enable_ddl_replication = off; " .
    "ALTER ROLE $db_user IN DATABASE $dbname RESET search_path";
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
    "SET spock.enable_ddl_replication = off; " .
    "SELECT spock.repset_remove_table('default', 'sp_a.sp_t'); " .
    "DROP TABLE sp_a.sp_t; DROP SCHEMA sp_a";
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[1], '-d', $dbname, '-c',
    "SET spock.enable_ddl_replication = off; " .
    "SELECT spock.repset_remove_table('default', 'public.sp_t'); " .
    "DROP TABLE public.sp_t";

# Scenario 26: --cleanup reads the manifest, so one it does not understand must
# stop it before it touches anything: an older format, a stage it does not
# know, or a layout it does not expect.  (A manifest the tool wrote is read
# back by the join and cleanup tests elsewhere.)
note("Scenario 26: unreadable manifests are refused by --cleanup");
sub manifest_json {
    my ($version, $stage, $databases) = @_;
    $databases //= qq([{"dbname": "$dbname", "node_dsn": "", )
                 . qq("source_slot_name": "", "source_reverse_sub_created": false, )
                 . qq("stage": "$stage", "peers": []}]);
    return qq({"version": $version, "status": "in_progress", )
         . qq("subscriber_name": "n3", "source_dsn": "$n1_dsn", )
         . qq("databases": $databases}\n);
}
for my $case (
    [ 'an older version',   manifest_json(2, 'verified') ],
    [ 'an unknown stage',   manifest_json(3, 'bogus') ],
    [ 'databases as an object', manifest_json(3, 'verified', qq({"dbname": "$dbname"})) ],
    [ 'peers as an object', manifest_json(3, 'verified',
          qq([{"dbname": "$dbname", "stage": "verified", "peers": {"node_name": "n2"}}])) ],
    [ 'an unexpected nested field', manifest_json(3, 'verified',
          qq([{"dbname": "$dbname", "stage": "verified", "extra": [1], "peers": []}])) ],
) {
    my ($what, $json) = @$case;
    my $dir26 = fresh_datadir();
    mkdir $dir26 or BAIL_OUT("cannot create $dir26");
    my $mf = "$dir26/spock_bidirectional_manifest.json";
    open my $fh, '>', $mf or BAIL_OUT("cannot write $mf");
    print $fh $json;
    close $fh;
    $before = log_size();
    ok(!system_maybe($SCS_BIN, '--bidirectional', '--cleanup',
                     '--pgdata', $dir26),
       "--cleanup refuses a manifest with $what");
    ok(-f $mf && -d $dir26, "the manifest and directory are left alone ($what)");
    remove_tree($dir26);
}

# =============================================================================
# CLEANUP
# =============================================================================
destroy_cluster('Cleanup');
done_testing();
