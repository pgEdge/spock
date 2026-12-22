# =============================================================================
# Test: 084_create_subscriber_exception_modes.pl
#
# Until the forwarding through the source is cleared, the new node applies
# exactly what the source committed, on a copy of the source, so any apply
# failure there means it is not a faithful copy.  Under
# spock.exception_behaviour = discard or transdiscard the failed transaction
# would be dropped and the origin would move on, and the join, which looks
# for a disabled subscription, would report a verified member with rows
# missing.  spock_create_subscriber therefore runs the new node with
# sub_disable from the start of the catchup until clear_forwarding() is done,
# and then restores the configured value.
#
# For each of transdiscard and discard (configured on the new node):
#   failure case  A CHECK constraint exists on the new node only.  The join
#                 is frozen right before the catchup subscription is enabled
#                 (SPOCK_CREATE_SUBSCRIBER_TEST_PAUSE_BEFORE=catchup_enable),
#                 the override must already be in effect, a row that violates
#                 the constraint is written on the source, and the join must
#                 abort; --cleanup then leaves nothing behind.
#   control case  The source and the peer already hold rows in their
#                 spock.exception_log.  The join must succeed, and the new
#                 node must end with its configured value, no leftover line
#                 in postgresql.auto.conf, no override record left in the
#                 manifest, and writable.
#   crash case    The join dies right after the coverage barrier with the
#                 override in effect.  The in-progress manifest records the
#                 configured value, and --cleanup, which keeps the data
#                 directory, puts it back (twice in a row is fine).
#   auto.conf     The configured value comes from postgresql.auto.conf: it is
#                 restored with SET, so that exact line is there afterwards.
# With sub_disable configured nothing is overridden and the join succeeds.
# =============================================================================

use strict;
use warnings;
use Test::More;
use File::Path qw(remove_tree);
use POSIX qw(WNOHANG);
use lib '.';
use SpockTest qw(create_cluster cross_wire destroy_cluster system_or_bail
                 system_maybe get_test_config scalar_query
                 wait_for_pg_ready
                 output_plugin_libraries_conf
                 track_child track_datadir teardown_joined_node);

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

create_cluster(2, 'Create bidirectional 2-node cluster');

my $config      = get_test_config();
my $node_ports  = $config->{node_ports};
my $dbname      = $config->{db_name};
my $host        = $config->{host};
my $db_user     = $config->{db_user};
my $db_password = $config->{db_password};
my $pg_bin      = $config->{pg_bin};
my $log_dir     = $config->{log_dir};

my $n1_dsn = "host=$host port=$node_ports->[0] dbname=$dbname"
           . " user=$db_user password=$db_password";

cross_wire(2, ['n1', 'n2'], 'Cross-wire n1 <-> n2 bidirectionally');

sub spawn_background {
    my ($logfile, @cmd) = @_;
    my $pid = fork();
    die "fork() failed: $!" unless defined $pid;
    if ($pid == 0) {
        open(my $fh, '>>', $logfile) or die "Cannot open $logfile: $!";
        open(STDOUT, '>&', $fh) or die $!;
        open(STDERR, '>&', $fh) or die $!;
        close($fh);
        setpgrp(0, 0);    # own process group, so the END cleanup reaches pg_basebackup too
        exec(@cmd) or POSIX::_exit(127);
    }
    track_child($pid);
    return $pid;
}

sub wait_for_pid {
    my ($pid, $timeout) = @_;
    for (1 .. $timeout) {
        my $r = waitpid($pid, WNOHANG);
        return (($? & 127) ? 128 + ($? & 127) : ($? >> 8)) if $r == $pid;
        sleep(1);
    }
    return undef;
}

sub wait_for_zero_lag {
    my ($node_num, $timeout) = @_;
    for (1 .. $timeout) {
        my $lag = scalar_query($node_num,
            "SELECT COUNT(*) FROM pg_replication_slots" .
            " WHERE slot_type = 'logical' AND plugin = 'spock_output'" .
            " AND (confirmed_flush_lsn IS NULL OR confirmed_flush_lsn < pg_current_wal_lsn())");
        return 1 if defined $lag && $lag eq '0';
        sleep(1);
    }
    return 0;
}

sub wait_for_file {
    my ($path, $timeout) = @_;
    for (1 .. $timeout) {
        return 1 if -f $path;
        sleep(1);
    }
    return 0;
}

sub slurp {
    my ($path) = @_;
    return '' unless -f $path;
    open my $fh, '<', $path or die "cannot read $path: $!";
    local $/;
    my $t = <$fh>;
    close $fh;
    return $t;
}

system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
    'CREATE TABLE t084 (id serial PRIMARY KEY, val text)';
system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname, '-c',
    "INSERT INTO t084 (val) SELECT 'pre' || g FROM generate_series(1, 50) g";
ok(wait_for_zero_lag(1, 60), 'n1 -> n2 drained before the joins')
    or BAIL_OUT('replication never drained');
ok(wait_for_zero_lag(2, 60), 'n2 -> n1 drained before the joins')
    or BAIL_OUT('replication never drained');

my $n3_port    = $node_ports->[1] + 1;
my $n3_datadir = '/tmp/tmp_spock_node_2_datadir_084_modes';
track_datadir($n3_datadir);
my $n3_pending = "${n3_datadir}.spock_bidir_pending.json";
my $n3_paused  = "${n3_datadir}.spock_bidir_test_paused";
my $n3_resume  = "${n3_datadir}.spock_bidir_test_resume";
my $n3_dsn     = "host=$host port=$n3_port dbname=$dbname"
               . " user=$db_user password=$db_password";
my $n3_conf    = '/tmp/tmp_spock_node_2_postgresql.conf.override_084';

sub n3_query {
    my ($sql) = @_;
    my $out = `$pg_bin/psql -X -p $n3_port -d $dbname -t -A -c "$sql" 2>&1`;
    chomp $out;
    return $out;
}

sub write_n3_conf {
    my ($mode) = @_;
    open my $conf_fh, '>', $n3_conf or die "Cannot write $n3_conf: $!";
    print $conf_fh "shared_preload_libraries='spock'\n";
    print $conf_fh output_plugin_libraries_conf($pg_bin);
    print $conf_fh "wal_level=logical\n";
    print $conf_fh "spock.exception_behaviour=$mode\n";
    print $conf_fh "spock.conflict_resolution=last_update_wins\n";
    print $conf_fh "track_commit_timestamp=on\n";
    print $conf_fh "port=$n3_port\n";
    print $conf_fh "listen_addresses='*'\n";
    print $conf_fh "logging_collector=on\n";
    print $conf_fh "log_directory='$log_dir'\n";
    print $conf_fh "log_filename='00${n3_port}.log'\n";
    close $conf_fh;
}

sub fresh_n3 {
    remove_tree($n3_datadir) if -d $n3_datadir;
    unlink($n3_pending, $n3_paused, $n3_resume);
}

# Start the join in the background; $pause_at and $fail_after are step names
# or undef.
sub start_join {
    my ($tag, $pause_at, $fail_after, @extra) = @_;
    my $log = "$log_dir/scs_084_$tag.log";
    unlink($log);
    local $ENV{SPOCK_CREATE_SUBSCRIBER_TEST_PAUSE_BEFORE} = $pause_at
        if defined $pause_at;
    local $ENV{SPOCK_CREATE_SUBSCRIBER_TEST_FAIL_AFTER} = $fail_after
        if defined $fail_after;
    my $pid = spawn_background($log,
        $SCS_BIN, '--bidirectional',
        '--pgdata',          $n3_datadir,
        '--subscriber-name', 'n3',
        '--provider-dsn',    $n1_dsn,
        '--subscriber-dsn',  $n3_dsn,
        '--postgresql-conf', $n3_conf,
        '--stall-timeout',   '30',
        '--max-wait',        '180',
        @extra);
    return ($pid, $log);
}

sub terminate_child {
    my ($pid) = @_;
    return unless defined $pid && $pid > 0;
    kill('TERM', -$pid);
    for (1 .. 30) { return if waitpid($pid, WNOHANG) == $pid; sleep(1); }
    kill('KILL', -$pid);
    waitpid($pid, 0);
}

# ---------------------------------------------------------------------------
# failure case: a row that cannot be applied on the new node, written while
# the override is in effect
# ---------------------------------------------------------------------------
sub failure_case {
    my ($mode) = @_;

    write_n3_conf($mode);
    fresh_n3();
    my ($pid, $log) = start_join("fail_$mode", 'catchup_enable', undef);

    ok(wait_for_file($n3_paused, 240),
       "[$mode] join paused right before the catchup subscription is enabled")
        or do { diag(slurp($log)); terminate_child($pid); return; };

    is(n3_query("SHOW spock.exception_behaviour"), 'sub_disable',
       "[$mode] the new node runs with sub_disable although $mode is configured");
    like(slurp("$n3_datadir/postgresql.auto.conf"),
         qr/^spock\.exception_behaviour\s*=\s*'sub_disable'/m,
         "[$mode] the override is in postgresql.auto.conf");

    ok(system_maybe("$pg_bin/psql", '-X', '-q', '-p', $n3_port, '-d', $dbname,
           '-c', "ALTER TABLE t084 ADD CONSTRAINT t084_no_poison CHECK (val <> 'poison')"),
       "[$mode] CHECK constraint added on the new node only");
    system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname,
        '-c', "INSERT INTO t084 (val) VALUES ('before_$mode'), ('poison'), ('after_$mode')";

    open(my $rf, '>', $n3_resume) or die $!;
    close($rf);

    my $rc = wait_for_pid($pid, 300);
    ok(defined $rc, "[$mode] the utility exited on its own")
        or do { diag(slurp($log)); terminate_child($pid); $rc = -1; };
    isnt($rc, 0, "[$mode] the join fails instead of reporting a verified member");
    like(slurp($log), qr/was disabled/,
         "[$mode] it fails because the catchup subscription was disabled");

    my $clog = "$log_dir/scs_084_cleanup_$mode.log";
    unlink($clog);
    my $cpid = spawn_background($clog, $SCS_BIN, '--bidirectional',
                                '--cleanup', '--pgdata', $n3_datadir);
    my $crc = wait_for_pid($cpid, 120);
    is($crc, 0, "[$mode] --cleanup exits 0 at the first attempt")
        or diag(slurp($clog));
    ok(-d $n3_datadir, "[$mode] --cleanup keeps the new node's data directory");
    remove_tree($n3_datadir);
    is(scalar_query(1, "SELECT COUNT(*) FROM pg_replication_slots"
                     . " WHERE slot_name LIKE 'spk_%n3%'"),
       '0', "[$mode] no slot for the new node is left on n1");

    # rows written for this case must not leak into the next one
    system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname,
        '-c', "DELETE FROM t084 WHERE val IN ('before_$mode', 'poison', 'after_$mode')";
    ok(wait_for_zero_lag(1, 60), "[$mode] n1 -> n2 drained after the failed join");
}

# ---------------------------------------------------------------------------
# control case: existing exception_log rows on the source and the peer
# ---------------------------------------------------------------------------
sub control_case {
    my ($mode) = @_;

    write_n3_conf($mode);
    fresh_n3();

    for my $n (1, 2) {
        system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[$n - 1],
            '-d', $dbname, '-c',
            "INSERT INTO spock.exception_log (remote_origin, remote_commit_ts,"
          . " command_counter, retry_errored_at, remote_xid, error_message)"
          . " VALUES (1, now(), 1, now(), 1, 'pre-existing exception $mode')";
    }

    my ($pid, $log) = start_join("ctl_$mode", undef, undef);
    my $rc = wait_for_pid($pid, 400);
    ok(defined $rc, "[$mode control] the utility exited on its own")
        or do { diag(slurp($log)); terminate_child($pid); $rc = -1; };
    is($rc, 0, "[$mode control] the join succeeds with exceptions already logged"
             . " on the source and the peer")
        or diag(slurp($log));

    is(n3_query("SHOW spock.exception_behaviour"), $mode,
       "[$mode control] the new node ends with its configured value");
    unlike(slurp("$n3_datadir/postgresql.auto.conf"),
           qr/spock\.exception_behaviour/,
           "[$mode control] no spock.exception_behaviour line is left in postgresql.auto.conf");
    is(n3_query("SHOW spock.readonly"), 'off',
       "[$mode control] the new node is writable");
    like(slurp("$n3_datadir/spock_bidirectional_manifest.json"),
         qr/"status":\s*"complete"/, "[$mode control] the manifest says complete");
    unlike(slurp("$n3_datadir/spock_bidirectional_manifest.json"),
           qr/exception_behaviour_orig/,
           "[$mode control] the completed manifest holds no override record");

    system_or_bail "$pg_bin/psql", '-q', '-p', $node_ports->[0], '-d', $dbname,
        '-c', "INSERT INTO t084 (val) VALUES ('post_join_$mode')";
    my $got = 0;
    for (1 .. 30) {
        $got = n3_query("SELECT COUNT(*) FROM t084 WHERE val = 'post_join_$mode'");
        last if $got eq '1';
        sleep(1);
    }
    is($got, '1', "[$mode control] a post-join write on n1 reaches the new node");

    ok(teardown_joined_node($n3_port, 'n3', $n3_datadir,
                            $node_ports->[0], $node_ports->[1]),
       "[$mode control] the new node is taken out of the cluster again")
        or BAIL_OUT("teardown of $n3_datadir failed");
    ok(wait_for_zero_lag(1, 60), "[$mode control] n1 -> n2 drained after the teardown");
}

# ---------------------------------------------------------------------------
# crash case: the join dies with the override in effect; --cleanup restores
# ---------------------------------------------------------------------------
sub crash_case {
    my ($mode) = @_;

    write_n3_conf($mode);
    fresh_n3();
    my ($pid, $log) = start_join("crash_$mode", undef, 'coverage_barrier');
    my $rc = wait_for_pid($pid, 400);
    ok(defined $rc, "[$mode crash] the utility exited on its own")
        or do { diag(slurp($log)); terminate_child($pid); $rc = -1; };
    isnt($rc, 0, "[$mode crash] the join died after the coverage barrier");
    like(slurp($log), qr/test-injected failure after step "coverage_barrier"/,
         "[$mode crash] it died where the test injected the failure");

    my $manifest = "$n3_datadir/spock_bidirectional_manifest.json";
    like(slurp($manifest), qr/"status":\s*"in_progress"/,
         "[$mode crash] the manifest is in progress");
    like(slurp($manifest), qr/"exception_behaviour_orig":\s*"$mode"/,
         "[$mode crash] the manifest records the configured value");
    like(slurp($manifest), qr/"exception_behaviour_orig_in_auto_conf":\s*false/,
         "[$mode crash] ... and that it did not come from postgresql.auto.conf");
    like(slurp("$n3_datadir/postgresql.auto.conf"),
         qr/^spock\.exception_behaviour\s*=\s*'sub_disable'/m,
         "[$mode crash] the override is still in postgresql.auto.conf");

    my $clog = "$log_dir/scs_084_crash_cleanup_$mode.log";
    unlink($clog);
    my $cpid = spawn_background($clog, $SCS_BIN, '--bidirectional',
                                '--cleanup', '--pgdata', $n3_datadir);
    my $crc = wait_for_pid($cpid, 120);
    is($crc, 0, "[$mode crash] --cleanup exits 0") or diag(slurp($clog));
    like(slurp($clog), qr/Restoring spock\.exception_behaviour = '$mode'/,
         "[$mode crash] --cleanup restores the recorded value");
    ok(-d $n3_datadir, "[$mode crash] the data directory is kept");
    unlike(slurp("$n3_datadir/postgresql.auto.conf"),
           qr/spock\.exception_behaviour/,
           "[$mode crash] no override is left in postgresql.auto.conf");
    ok(!-f $manifest, "[$mode crash] the manifest is gone after a complete cleanup");

    my $clog2 = "$log_dir/scs_084_crash_cleanup2_$mode.log";
    unlink($clog2);
    $cpid = spawn_background($clog2, $SCS_BIN, '--bidirectional',
                             '--cleanup', '--pgdata', $n3_datadir);
    is(wait_for_pid($cpid, 120), 0, "[$mode crash] a second --cleanup is fine")
        or diag(slurp($clog2));
    unlike(slurp("$n3_datadir/postgresql.auto.conf"),
           qr/spock\.exception_behaviour/,
           "[$mode crash] still no override after the second --cleanup");
    is(scalar_query(1, "SELECT COUNT(*) FROM pg_replication_slots"
                     . " WHERE slot_name LIKE 'spk_%n3%'"),
       '0', "[$mode crash] no slot for the new node is left on n1");
    remove_tree($n3_datadir);
    unlink($n3_pending);
    ok(wait_for_zero_lag(1, 60), "[$mode crash] n1 -> n2 drained after the cleanup");
}

# ---------------------------------------------------------------------------
# auto.conf case: the configured value comes from postgresql.auto.conf
# ---------------------------------------------------------------------------
sub auto_conf_case {
    my $orig = 'transdiscard';

    write_n3_conf('discard');    # postgresql.conf says discard ...
    my $auto = '/tmp/tmp_spock_node_2_postgresql.auto.conf.override_084';
    open my $afh, '>', $auto or die "Cannot write $auto: $!";
    print $afh "spock.exception_behaviour = '$orig'\n";    # ... auto.conf wins
    close $afh;
    fresh_n3();

    my ($pid, $log) = start_join("auto", 'catchup_enable', undef,
                                 '--postgresql-auto-conf', $auto);
    ok(wait_for_file($n3_paused, 240),
       "[auto.conf] join paused right before the catchup subscription is enabled")
        or do { diag(slurp($log)); terminate_child($pid); unlink($auto); return; };
    like(slurp("$n3_datadir/spock_bidirectional_manifest.json"),
         qr/"exception_behaviour_orig":\s*"$orig"/,
         "[auto.conf] the manifest records the value from postgresql.auto.conf");
    like(slurp("$n3_datadir/spock_bidirectional_manifest.json"),
         qr/"exception_behaviour_orig_in_auto_conf":\s*true/,
         "[auto.conf] ... and that it came from there");
    is(n3_query("SHOW spock.exception_behaviour"), 'sub_disable',
       "[auto.conf] the override is in effect");
    open(my $rf, '>', $n3_resume) or die $!;
    close($rf);

    my $rc = wait_for_pid($pid, 400);
    is($rc, 0, "[auto.conf] the join succeeds") or diag(slurp($log));
    is(n3_query("SHOW spock.exception_behaviour"), $orig,
       "[auto.conf] the new node ends with the value from postgresql.auto.conf");
    my @lines = grep { /^spock\.exception_behaviour\s*=/ }
                split(/\n/, slurp("$n3_datadir/postgresql.auto.conf"));
    is(scalar(@lines), 1, "[auto.conf] exactly one spock.exception_behaviour line is left");
    like($lines[0] // '', qr/^spock\.exception_behaviour\s*=\s*'$orig'$/,
         "[auto.conf] ... and it is the original one");
    unlike(slurp("$n3_datadir/spock_bidirectional_manifest.json"),
           qr/exception_behaviour_orig/,
           "[auto.conf] the completed manifest holds no override record");
    ok(teardown_joined_node($n3_port, 'n3', $n3_datadir,
                            $node_ports->[0], $node_ports->[1]),
       "[auto.conf] the new node is taken out of the cluster again");
    unlink($auto);
}

failure_case('transdiscard');
control_case('transdiscard');
failure_case('discard');
control_case('discard');
crash_case('transdiscard');
auto_conf_case();

# sub_disable configured: nothing is overridden
{
    my $mode = 'sub_disable';
    write_n3_conf($mode);
    fresh_n3();
    my ($pid, $log) = start_join("ctl_$mode", 'catchup_enable', undef);
    ok(wait_for_file($n3_paused, 240),
       "[$mode] join paused right before the catchup subscription is enabled")
        or do { diag(slurp($log)); terminate_child($pid); };
    unlike(slurp("$n3_datadir/postgresql.auto.conf"),
           qr/spock\.exception_behaviour/,
           "[$mode] nothing was written to postgresql.auto.conf");
    open(my $rf, '>', $n3_resume) or die $!;
    close($rf);
    my $rc = wait_for_pid($pid, 400);
    is($rc, 0, "[$mode] the join succeeds") or diag(slurp($log));
    is(n3_query("SHOW spock.exception_behaviour"), $mode,
       "[$mode] the new node still runs with sub_disable");
    unlike(slurp("$n3_datadir/postgresql.auto.conf"),
           qr/spock\.exception_behaviour/,
           "[$mode] postgresql.auto.conf has no spock.exception_behaviour line");
    ok(teardown_joined_node($n3_port, 'n3', $n3_datadir,
                            $node_ports->[0], $node_ports->[1]),
       "[$mode] the new node is taken out of the cluster again");
}

unlink($n3_conf, $n3_paused, $n3_resume);
destroy_cluster('Destroy 2-node cluster');
done_testing();
