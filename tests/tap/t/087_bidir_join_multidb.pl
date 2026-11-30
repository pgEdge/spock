use strict;
use warnings;
use Test::More;
use File::Path qw(remove_tree);
use POSIX qw(:sys_wait_h);
use lib '.';
use SpockTest qw(create_cluster cross_wire destroy_cluster system_or_bail
                 system_maybe get_test_config scalar_query
                 wait_for_pg_ready output_plugin_libraries_conf
                 track_datadir track_child);

# =============================================================================
# --bidirectional with several databases.
#
# Two nodes (n1, n2) run two spock databases, each cross-wired.  A third node
# joins both with one base backup.  Checked here:
#
#   - an unlisted spock database on the source is rejected before any slot;
#   - a join that fails part way through (after the first database's reverse
#     subscriptions exist) is removed completely by --cleanup, in every
#     database and on every node;
#   - a join that succeeds leaves both databases live and replicating both
#     ways, with a manifest that records both as verified.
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

create_cluster(2, 'Create 2-node cluster');

my $config      = get_test_config();
my $node_ports  = $config->{node_ports};
my $db1         = $config->{db_name};
my $db2         = 'mdb2';
my $host        = $config->{host};
my $db_user     = $config->{db_user};
my $db_password = $config->{db_password};
my $pg_bin      = $config->{pg_bin};
my $log_dir     = $config->{log_dir};

my $n1_dsn = "host=$host port=$node_ports->[0] dbname=$db1"
           . " user=$db_user password=$db_password";

sub dbq {
    my ($port, $db, $sql) = @_;
    open(my $fh, '-|', "$pg_bin/psql", '-X', '-t', '-A', '-p', $port,
         '-d', $db, '-c', $sql) or die "cannot run psql: $!";
    local $/;
    my $out = <$fh>;
    close $fh;
    $out //= '';
    $out =~ s/^\s+|\s+$//g;
    return $out;
}

sub wait_for {
    my ($timeout, $code) = @_;
    for (1 .. $timeout) {
        return 1 if $code->();
        sleep(1);
    }
    return 0;
}

# ---- database 1 is wired by the harness; wire database 2 the same way
cross_wire(2, ['n1', 'n2'], 'Cross-wire n1 <-> n2 in the first database');

for my $i (0, 1) {
    my $p = $node_ports->[$i];
    my $n = 'n' . ($i + 1);
    system_or_bail "$pg_bin/psql", '-X', '-p', $p, '-d', 'postgres', '-c',
        "CREATE DATABASE $db2";
    system_or_bail "$pg_bin/psql", '-X', '-p', $p, '-d', $db2, '-c',
        "CREATE EXTENSION spock";
    system_or_bail "$pg_bin/psql", '-X', '-p', $p, '-d', $db2, '-c',
        "SELECT spock.node_create('$n', 'host=$host dbname=$db2 port=$p "
        . "user=$db_user password=$db_password')";
}
for my $i (0, 1) {
    my $j = 1 - $i;
    my ($src, $dst) = ('n' . ($i + 1), 'n' . ($j + 1));
    system_or_bail "$pg_bin/psql", '-X', '-p', $node_ports->[$i], '-d', $db2, '-c',
        "SELECT spock.sub_create('sub_${src}_${dst}', 'host=$host dbname=$db2 "
        . "port=$node_ports->[$j] user=$db_user password=$db_password', "
        . "ARRAY['default', 'default_insert_only', 'ddl_sql'], false, false)";
}
ok(wait_for(60, sub {
       dbq($node_ports->[0], $db2,
           "SELECT count(*) FROM spock.subscription WHERE sub_enabled") eq '1'
    && dbq($node_ports->[1], $db2,
           "SELECT count(*) FROM spock.subscription WHERE sub_enabled") eq '1' }),
   'the second database is cross-wired');

# ---- a table with data in each database
for my $case ([$db1, 't_one'], [$db2, 't_two']) {
    my ($db, $tbl) = @$case;
    system_or_bail "$pg_bin/psql", '-X', '-p', $node_ports->[0], '-d', $db, '-c',
        "CREATE TABLE $tbl (id int PRIMARY KEY, v text)";
    ok(wait_for(60, sub {
           dbq($node_ports->[1], $db,
               "SELECT count(*) FROM pg_tables WHERE tablename = '$tbl'") eq '1' }),
       "$tbl reached n2 in $db");
    system_or_bail "$pg_bin/psql", '-X', '-p', $node_ports->[0], '-d', $db, '-c',
        "INSERT INTO $tbl SELECT g, 'seed' FROM generate_series(1, 100) g";
    ok(wait_for(60, sub {
           dbq($node_ports->[1], $db, "SELECT count(*) FROM $tbl") eq '100' }),
       "$tbl rows reached n2 in $db");
}

sub wait_zero_lag {
    my ($timeout) = @_;
    return wait_for($timeout, sub {
        for my $i (0, 1) {
            for my $db ($db1, $db2) {
                my $lag = dbq($node_ports->[$i], $db,
                    "SELECT count(*) FROM pg_replication_slots"
                    . " WHERE slot_type = 'logical' AND plugin = 'spock_output'"
                    . " AND (confirmed_flush_lsn IS NULL"
                    . " OR confirmed_flush_lsn < pg_current_wal_lsn())");
                return 0 unless $lag eq '0';
            }
        }
        return 1;
    });
}
ok(wait_zero_lag(90), 'replication drained before the joins');

# The join needs a free background worker slot on the source and on the peer
# for each database, and how many the harness's default leaves free depends on
# the PostgreSQL version; give both nodes enough, as the refusal says.
for my $i (0, 1) {
    system_or_bail "$pg_bin/psql", '-X', '-p', $node_ports->[$i], '-d', 'postgres',
        '-c', "ALTER SYSTEM SET max_worker_processes = 20";
    system_or_bail "$pg_bin/pg_ctl", 'restart', '-w', '-D',
        $config->{node_datadirs}->[$i], '-m', 'fast',
        '-l', "$log_dir/n" . ($i + 1) . "_multidb_workers_restart.log";
    ok(wait_for_pg_ready($host, $node_ports->[$i], $pg_bin, 30),
       'n' . ($i + 1) . ' restarted with more worker processes')
        or BAIL_OUT('cannot continue without the node');
}
ok(wait_zero_lag(90), 'replication drained after the restarts');

# ---- the new node
my $n3_port    = $node_ports->[1] + 1;
my $n3_datadir = '/tmp/tmp_spock_node_2_datadir_bidir_multidb';
track_datadir($n3_datadir);
my $n3_pending = "${n3_datadir}.spock_bidir_pending.json";
my $manifest   = "$n3_datadir/spock_bidirectional_manifest.json";
my $n3_dsn     = "host=$host port=$n3_port dbname=$db1"
               . " user=$db_user password=$db_password";

my $n3_conf = '/tmp/tmp_spock_node_2_postgresql.conf.override.multidb';
open my $conf_fh, '>', $n3_conf or die "Cannot write $n3_conf: $!";
print $conf_fh "shared_buffers=1GB\n";
print $conf_fh "shared_preload_libraries='spock'\n";
print $conf_fh output_plugin_libraries_conf($pg_bin);
print $conf_fh "wal_level=logical\n";
print $conf_fh "max_replication_slots=20\n";
print $conf_fh "max_wal_senders=20\n";
print $conf_fh "max_worker_processes=20\n";
print $conf_fh "spock.enable_ddl_replication=on\n";
print $conf_fh "spock.include_ddl_repset=on\n";
print $conf_fh "spock.allow_ddl_from_functions=on\n";
print $conf_fh "spock.exception_behaviour=sub_disable\n";
print $conf_fh "spock.conflict_resolution=last_update_wins\n";
print $conf_fh "track_commit_timestamp=on\n";
print $conf_fh "port=$n3_port\n";
print $conf_fh "listen_addresses='*'\n";
print $conf_fh "logging_collector=on\n";
print $conf_fh "log_directory='$log_dir'\n";
print $conf_fh "log_filename='00${n3_port}.log'\n";
close $conf_fh;

# A second configuration for n3 that keeps the cluster's own policy, so that
# the join's override of spock.exception_behaviour has something to restore.
my $n3_conf_td = "$n3_conf.transdiscard";
{
    open my $in, '<', $n3_conf or die "Cannot read $n3_conf: $!";
    local $/;
    my $c = <$in>;
    close $in;
    $c =~ s/^spock\.exception_behaviour=.*$/spock.exception_behaviour=transdiscard/m;
    open my $out, '>', $n3_conf_td or die "Cannot write $n3_conf_td: $!";
    print $out $c;
    close $out;
}

sub n3_args {
    my (@dbs) = @_;
    return n3_args_conf($n3_conf, @dbs);
}

sub n3_args_conf {
    my ($conf, @dbs) = @_;
    return ($SCS_BIN, '--bidirectional',
            '--pgdata',          $n3_datadir,
            '--subscriber-name', 'n3',
            '--provider-dsn',    $n1_dsn,
            '--subscriber-dsn',  $n3_dsn,
            '--postgresql-conf', $conf,
            '--databases',       join(',', @dbs));
}

sub source_slots_for_n3 {
    my $c = 0;
    for my $i (0, 1) {
        $c += dbq($node_ports->[$i], 'postgres',
                  "SELECT count(*) FROM pg_replication_slots WHERE slot_name LIKE 'spk_%n3%'");
    }
    return $c;
}

# =============================================================================
# TEST: a spock database that is not listed is rejected before any slot.
# =============================================================================
remove_tree($n3_datadir) if -d $n3_datadir;
unlink($n3_pending) if -f $n3_pending;
ok(!system_maybe(n3_args($db1)),
   'a spock database missing from --databases is rejected');
is(source_slots_for_n3(), 0, 'no slot was created for the rejected join');
ok(!-e $n3_datadir && !-e $n3_pending,
   'the rejected join left no data directory or sidecar');

# =============================================================================
# TEST: a database named twice is rejected before any slot.
# =============================================================================
{
    my $out = `@{[ join(' ', map { "'$_'" } n3_args($db1, $db2, $db1)) ]} 2>&1`;
    isnt($?, 0, 'a database named twice is rejected');
    like($out, qr/database "\Q$db1\E" is named more than once/,
         'the rejection names the database');
    is(source_slots_for_n3(), 0, 'no slot was created for the rejected join');
    ok(!-e $n3_datadir && !-e $n3_pending,
       'the rejected join left no data directory or sidecar');
}

# =============================================================================
# TEST: a peer's room is counted for every database.  n2 is given exactly one
# free replication slot (a restart is needed): enough for one database, not for
# two, so the two-database join is refused before anything is created, and a
# one-database join of the same peer is not.
# =============================================================================
{
    my $n2_datadir = $config->{node_datadirs}->[1];
    my $n2_slots = dbq($node_ports->[1], 'postgres',
                       "SELECT count(*) FROM pg_replication_slots");
    system_or_bail "$pg_bin/psql", '-X', '-p', $node_ports->[1], '-d', 'postgres',
        '-c', "ALTER SYSTEM SET max_replication_slots = " . ($n2_slots + 1);
    system_or_bail "$pg_bin/pg_ctl", 'restart', '-w', '-D', $n2_datadir, '-m', 'fast',
        '-l', "$log_dir/n2_multidb_restart.log";
    ok(wait_for_pg_ready($host, $node_ports->[1], $pg_bin, 30),
       'n2 restarted with one free replication slot')
        or BAIL_OUT('cannot continue without n2 back up');
    ok(wait_zero_lag(90), 'replication drained after the n2 restart');

    remove_tree($n3_datadir) if -d $n3_datadir;
    unlink($n3_pending) if -f $n3_pending;
    my $out = `@{[ join(' ', map { "'$_'" } n3_args($db1, $db2)) ]} 2>&1`;
    isnt($?, 0, 'two databases do not fit on a peer with one free slot');
    like($out, qr/"n2" has 1 free replication slot\(s\) but the join needs 2/,
         'the refusal names the peer and counts both databases');
    is(source_slots_for_n3(), 0, 'no slot was created for the refused join');
    ok(!-e $n3_datadir && !-e $n3_pending,
       'the refused join left no data directory or sidecar');

    system_or_bail "$pg_bin/psql", '-X', '-p', $node_ports->[1], '-d', 'postgres',
        '-c', "ALTER SYSTEM RESET max_replication_slots";
    system_or_bail "$pg_bin/pg_ctl", 'restart', '-w', '-D', $n2_datadir, '-m', 'fast',
        '-l', "$log_dir/n2_multidb_restore.log";
    ok(wait_for_pg_ready($host, $node_ports->[1], $pg_bin, 30),
       'n2 restarted with its normal slot limit')
        or BAIL_OUT('cannot continue without n2 back up');
    ok(wait_zero_lag(90), 'replication drained after the restore');
}

# =============================================================================
# TEST: a join that fails after the first database's reverse subscriptions
# exist is removed completely by --cleanup, in both databases.
# =============================================================================
{
    local $ENV{SPOCK_CREATE_SUBSCRIBER_TEST_FAIL_AFTER} = 'reverse_subs';
    ok(!system_maybe(n3_args($db1, $db2)),
       'the injected failure aborts the two-database join');
}
ok(-f $manifest, 'the manifest of the failed join is in place');
{
    open my $fh, '<', $manifest or die "Cannot read $manifest: $!";
    local $/;
    my $m = <$fh>;
    close $fh;
    my @names = $m =~ /"dbname":\s*"([^"]+)"/g;
    is_deeply([sort @names], [sort ($db1, $db2)],
              'the manifest records both databases');
    my @slots = $m =~ /"source_slot_name":\s*"(spk_[^"]+)"/g;
    is(scalar(@slots), 2, 'the manifest records a source slot for each database');
    ok($m =~ /"stage":\s*"peers_enabled"/,
       'a database that finished catching up is recorded as such');
}
cmp_ok(source_slots_for_n3(), '>=', 4,
       'slots for n3 exist on the existing nodes in both databases');

ok(system_maybe($SCS_BIN, '--bidirectional', '--cleanup',
                '--pgdata', $n3_datadir),
   '--cleanup succeeds');
is(source_slots_for_n3(), 0, 'every slot for n3 is gone from n1 and n2');
for my $i (0, 1) {
    for my $db ($db1, $db2) {
        is(dbq($node_ports->[$i], $db,
               "SELECT count(*) FROM spock.subscription WHERE sub_name LIKE '%n3%'"),
           '0', 'no subscription involving n3 remains on n' . ($i + 1) . " in $db");
    }
}
ok(-d $n3_datadir && !-e $manifest && !-e $n3_pending,
   'the manifest and sidecar are gone and the data directory is left to the operator');
remove_tree($n3_datadir);
ok(wait_zero_lag(60), 'replication is still healthy after the cleanup');

# =============================================================================
# TEST: a join that fails after the first database's source slot exists, before
# the second database's, is removed by --cleanup from the pending record alone.
# =============================================================================
{
    local $ENV{SPOCK_CREATE_SUBSCRIBER_TEST_FAIL_AFTER} = 'first_source_slot';
    ok(!system_maybe(n3_args($db1, $db2)),
       'the injected failure aborts the join after the first source slot');
}
is(source_slots_for_n3(), 1, 'the first database has a slot, the second has none yet');
ok(-f $n3_pending && !-e $n3_datadir,
   'the pending record exists before any base backup');
ok(system_maybe($SCS_BIN, '--bidirectional', '--cleanup',
                '--pgdata', $n3_datadir),
   '--cleanup succeeds from the pending record');
is(source_slots_for_n3(), 0, 'the slot is gone');
ok(!-e $n3_pending, 'the pending record is gone');

# =============================================================================
# TEST: the source slot is recorded before it is created.  The join is stopped
# just after the pending record is written, before the first slot exists; the
# record already names the slot, the source has none, and --cleanup finishes
# cleanly.
# =============================================================================
{
    local $ENV{SPOCK_CREATE_SUBSCRIBER_TEST_FAIL_AFTER} = 'source_slot_recorded';
    ok(!system_maybe(n3_args($db1, $db2)),
       'the injected failure aborts the join once the first slot is recorded');
}
is(source_slots_for_n3(), 0, 'the source has no slot for n3 yet');
{
    my $pending = '';
    if (open my $pf, '<', $n3_pending) {
        local $/;
        $pending = <$pf>;
        close $pf;
    }
    like($pending, qr/"source_slot_name":\s*"spk_[^"]*n3[^"]*"/,
         'the pending record already names the slot');
}
ok(system_maybe($SCS_BIN, '--bidirectional', '--cleanup',
                '--pgdata', $n3_datadir),
   '--cleanup succeeds although the recorded slot was never created');
is(source_slots_for_n3(), 0, 'no slot is left');
ok(!-e $n3_pending, 'the pending record is gone');

# =============================================================================
# TEST: n3 killed while the second database catches up, with the cluster's own
# spock.exception_behaviour in force, and a peer that is down when --cleanup
# runs.  The first run cleans every database it can reach and puts the
# configured exception behaviour back, but keeps the record; once the peer is
# back, a second run finishes.
# =============================================================================
{
    local $/;
    my $paused = "${n3_datadir}.spock_bidir_test_paused";
    my $resume = "${n3_datadir}.spock_bidir_test_resume";
    my $logf   = "$log_dir/087_killed_join.log";
    unlink($paused, $resume);

    my $pid = fork();
    die "fork() failed: $!" unless defined $pid;
    if ($pid == 0) {
        $ENV{SPOCK_CREATE_SUBSCRIBER_TEST_PAUSE_BEFORE} = 'coverage_barrier';
        open(my $fh, '>>', $logf) or die $!;
        open(STDOUT, '>&', $fh) or die $!;
        open(STDERR, '>&', $fh) or die $!;
        close($fh);
        setpgrp(0, 0);
        exec(n3_args_conf($n3_conf_td, $db1, $db2)) or POSIX::_exit(127);
    }
    track_child($pid);

    # the first database reaches the barrier, then the second one does
    ok(wait_for(300, sub { -e $paused }), 'the first database reaches the barrier')
        or kill('KILL', -$pid);
    open my $r, '>', $resume or die $!;
    close $r;
    # The utility removes the resume file when it releases a pause and it is
    # not created again, so its absence tells that the first pause is over;
    # the marker alone could be seen again before this polls.
    ok(wait_for(60, sub { !-e $resume }), 'the first database is released');
    ok(wait_for(300, sub { -e $paused }), 'the second database reaches the barrier');

    # no existing node subscribes to n3 until every database has caught up,
    # and n3 stays read-only meanwhile
    for my $i (0, 1) {
        for my $db ($db1, $db2) {
            is(dbq($node_ports->[$i], $db,
                   "SELECT count(*) FROM spock.subscription WHERE sub_name LIKE '%n3'"),
               '0', 'n' . ($i + 1) . " has no subscription to n3 in $db yet");
        }
    }
    is(dbq($n3_port, 'postgres', "SHOW spock.readonly"), 'local',
       'n3 is still read-only while the second database catches up');

    my $auto = '';
    if (open my $af, '<', "$n3_datadir/postgresql.auto.conf") {
        $auto = <$af>;
        close $af;
    }
    like($auto, qr/spock\.exception_behaviour = 'sub_disable'/,
         'n3 runs under sub_disable while the second database catches up');

    kill('KILL', -$pid);
    waitpid($pid, 0);
    pass('the join is killed while the second database catches up');
    unlink($paused, $resume);

    my $n2_datadir = $config->{node_datadirs}->[1];
    system_or_bail "$pg_bin/pg_ctl", 'stop', '-w', '-D', $n2_datadir, '-m', 'fast';

    ok(!system_maybe($SCS_BIN, '--bidirectional', '--cleanup',
                     '--pgdata', $n3_datadir),
       '--cleanup reports that it could not finish while a peer is down');
    ok(-f $manifest, 'the record is kept so that --cleanup can be retried');
    is(dbq($node_ports->[0], 'postgres',
           "SELECT count(*) FROM pg_replication_slots WHERE slot_name LIKE 'spk_%n3%'"),
       '0', 'the source has dropped its slots for n3 in both databases');
    $auto = '';
    if (open my $af, '<', "$n3_datadir/postgresql.auto.conf") {
        $auto = <$af>;
        close $af;
    }
    unlike($auto, qr/spock\.exception_behaviour\s*=\s*'sub_disable'/,
           'the configured exception behaviour is back although a peer was down');

    system_or_bail "$pg_bin/pg_ctl", 'start', '-w', '-D', $n2_datadir,
        '-l', "$log_dir/n2_multidb_start.log";
    ok(wait_for_pg_ready($host, $node_ports->[1], $pg_bin, 30),
       'n2 is back') or BAIL_OUT('cannot continue without n2');
    ok(system_maybe($SCS_BIN, '--bidirectional', '--cleanup',
                    '--pgdata', $n3_datadir),
       'the second --cleanup finishes');
    is(source_slots_for_n3(), 0, 'every slot for n3 is gone from n1 and n2');
    ok(!-e $manifest && !-e $n3_pending, 'the record is gone');
    remove_tree($n3_datadir);
    ok(wait_zero_lag(90), 'replication is healthy again');
}

# =============================================================================
# TEST: the join succeeds for both databases.
# =============================================================================
# A replication set that exists in the second database only, to see that each
# database's set state comes through on its own.
system_or_bail "$pg_bin/psql", '-X', '-p', $node_ports->[0], '-d', $db2, '-c',
    "SELECT spock.repset_create('rs_two')";
system_or_bail "$pg_bin/psql", '-X', '-p', $node_ports->[0], '-d', $db2, '-c',
    "SELECT spock.repset_add_table('rs_two', 't_two')";

ok(system_maybe(n3_args_conf($n3_conf_td, $db1, $db2)), 'the two-database join succeeds')
    or BAIL_OUT('the two-database join failed; see the output above');
ok(wait_for_pg_ready($host, $n3_port, $pg_bin, 60), 'n3 is running');

{
    open my $fh, '<', $manifest or die "Cannot read $manifest: $!";
    local $/;
    my $m = <$fh>;
    close $fh;
    ok($m =~ /"version":\s*3\b/ && $m =~ /"status":\s*"complete"/,
       'the manifest is version 3 and complete');
    my @stages = $m =~ /"stage":\s*"([^"]+)"/g;
    is_deeply(\@stages, ['verified', 'verified'],
              'both databases are recorded as verified');
}

is(dbq($n3_port, 'postgres', "SHOW spock.readonly"), 'off',
   'read-only mode was lifted');

is(dbq($n3_port, 'postgres', "SHOW spock.exception_behaviour"), 'transdiscard',
   'the configured exception behaviour is back after both databases');
{
    open my $af, '<', "$n3_datadir/postgresql.auto.conf" or die $!;
    local $/;
    my $auto = <$af>;
    close $af;
    unlike($auto, qr/spock\.exception_behaviour\s*=\s*'sub_disable'/,
           'no sub_disable override is left in postgresql.auto.conf');
}
my $rs_sql = "SELECT count(*) FROM spock.replication_set WHERE set_name = 'rs_two'";
is(dbq($n3_port, $db2, $rs_sql), '1', 'the replication set of the second database came through');
is(dbq($n3_port, $db1, $rs_sql), '0', 'it did not leak into the first database');
is(dbq($n3_port, $db2,
       "SELECT count(*) FROM spock.replication_set_table t"
       . " JOIN spock.replication_set s USING (set_id) WHERE s.set_name = 'rs_two'"),
   '1', 'its table membership came through');

for my $case ([$db1, 't_one'], [$db2, 't_two']) {
    my ($db, $tbl) = @$case;
    is(dbq($n3_port, $db, "SELECT count(*) FROM $tbl"), '100',
       "n3 has the seed rows of $tbl in $db");
    is(dbq($n3_port, $db, "SELECT node_name FROM spock.node_info()"), 'n3',
       "n3 is a spock node named n3 in $db");
    is(dbq($n3_port, $db,
           "SELECT count(*) FROM spock.subscription WHERE sub_enabled"), '2',
       "n3 subscribes to both existing nodes in $db");
    for my $i (0, 1) {
        is(dbq($node_ports->[$i], $db,
               "SELECT count(*) FROM spock.subscription"
               . " WHERE sub_name LIKE '%n3' AND sub_enabled"),
           '1', 'n' . ($i + 1) . " subscribes to n3 in $db");
    }
}

# data flows both ways in both databases
for my $case ([$db1, 't_one', 1000], [$db2, 't_two', 2000]) {
    my ($db, $tbl, $base) = @$case;
    system_or_bail "$pg_bin/psql", '-X', '-p', $n3_port, '-d', $db, '-c',
        "INSERT INTO $tbl VALUES ($base + 1, 'from n3')";
    system_or_bail "$pg_bin/psql", '-X', '-p', $node_ports->[0], '-d', $db, '-c',
        "INSERT INTO $tbl VALUES ($base + 2, 'from n1')";
    for my $target (['n1', $node_ports->[0], $base + 1],
                    ['n2', $node_ports->[1], $base + 1],
                    ['n2', $node_ports->[1], $base + 2],
                    ['n3', $n3_port,         $base + 2]) {
        my ($name, $port, $id) = @$target;
        ok(wait_for(60, sub {
               dbq($port, $db, "SELECT count(*) FROM $tbl WHERE id = $id") eq '1' }),
           "row $id of $tbl reached $name in $db");
    }
}

system_maybe("$pg_bin/pg_ctl", 'stop', '-D', $n3_datadir, '-m', 'fast');
remove_tree($n3_datadir) if -d $n3_datadir;
unlink($n3_pending) if -f $n3_pending;
destroy_cluster('Cleanup');
done_testing();
