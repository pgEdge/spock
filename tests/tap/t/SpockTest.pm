package SpockTest;

# Shared harness for the spock TAP suite.
#
# Every test gets its own port range and data directory root, so tests can
# run in parallel (prove -j) and a crashed test never poisons the next one.
# Anything that more than one test needs lives here, grouped by purpose:
#
#   Environment      test_name, test_tier, get_test_config, pg_bin, pg_major
#   Cluster          create_cluster, cross_wire, cross_wire_first_two,
#                    destroy_cluster
#   Node lifecycle   node_port, node_datadir, node_conninfo, start_node, stop_node,
#                    restart_node, kill_node, reload_node, wait_for_pg_ready
#   Physical standby create_standby, promote_standby, stop_standby,
#                    start_standby, standby_port, standby_datadir,
#                    standby_walreceiver_pid, wait_for_standby_catchup
#   Configuration    set_guc, reset_guc, append_conf, output_plugin_libraries_conf
#   Running SQL      psql, psql_or_bail, psql_ok, psql_fails, scalar_query,
#                    run_on_node, query_rows, psql_port, psql_port_or_bail,
#                    psql_background, psql_background_wait, psql_session
#   Spock objects    sub_create, sub_drop, sub_wait, repset_add_table,
#                    sub_skip_failed_xact, node_name
#   Waiting          wait_for_sub_status, wait_for_exception_log,
#                    poll_query_until, sync_nodes, wait_for_row,
#                    wait_for_table_count
#   Server logs      node_logfile, log_offset, log_since, wait_for_log,
#                    log_matches
#   Workers          apply_worker_pid, wait_for_apply_worker_restart,
#                    walsender_pid, restart_apply_worker
#   Shell            system_or_bail, system_maybe, command_ok
#   Zodan            zodan_load, zodan_add_node, zodan_remove_node
#   Spock builds     repo_root, spock_build_tree
#   Extras           ensure_lolor, injection_points_available, scratch_dir
#
# Node numbers are 1-based everywhere (n1, n2, ...), matching the names that
# create_cluster() registers with spock.node_create().  Wherever a helper
# takes a node number it also takes the name of a physical standby made by
# create_standby(), so psql('sb1', ...), scalar_query('sb1', ...),
# poll_query_until('sb1', ...), wait_for_log('sb1', ...) and
# set_guc('sb1', ...) work on a standby.

use strict;
use warnings;
use Exporter 'import';
use Test::More;
use File::Path qw(make_path remove_tree);
use File::Basename;
use File::Spec;
use Time::HiRes qw(usleep);
use Cwd;

our @EXPORT_OK = qw(
    test_name
    test_tier
    get_test_config
    pg_bin
    pg_major

    create_cluster
    cross_wire
    cross_wire_first_two
    destroy_cluster

    node_port
    node_datadir
    node_name
    node_conninfo
    start_node
    stop_node
    restart_node
    reload_node
    kill_node
    wait_for_pg_ready

    create_standby
    promote_standby
    stop_standby
    start_standby
    standby_port
    standby_datadir
    standby_walreceiver_pid
    wait_for_standby_catchup

    set_guc
    reset_guc
    append_conf
    output_plugin_libraries_conf

    psql
    psql_or_bail
    psql_ok
    psql_fails
    scalar_query
    run_on_node
    query_rows
    psql_port
    psql_port_or_bail
    psql_background
    psql_background_wait
    psql_session

    sub_create
    sub_drop
    sub_wait
    repset_add_table
    sub_skip_failed_xact

    wait_for_sub_status
    wait_for_exception_log
    poll_query_until
    sync_nodes
    wait_for_row
    wait_for_table_count

    node_logfile
    log_offset
    log_since
    wait_for_log
    log_matches

    apply_worker_pid
    wait_for_apply_worker_restart
    walsender_pid
    restart_apply_worker

    system_or_bail
    system_maybe
    command_ok

    zodan_load
    zodan_add_node
    zodan_remove_node

    repo_root
    spock_build_tree

    ensure_lolor
    injection_points_available
    scratch_dir
);

our %EXPORT_TAGS = (all => \@EXPORT_OK);

# ---------------------------------------------------------------------------
# Environment
# ---------------------------------------------------------------------------

my $HOST        = '127.0.0.1';
my $DB_NAME     = 'regression';
my $DB_USER     = 'regression';
my $DB_PASSWORD = 'regression';

# Poll every 0.1s, as PostgreSQL::Test does.  Most of what the wait_*
# helpers watch for lands in well under a second.
my $POLL_INTERVAL_US = 100_000;
my $POLL_PER_SECOND  = 10;

# PostgreSQL binaries come from PATH.
my $PG_BIN = '';
for my $path (split(':', $ENV{PATH})) {
    if (-x "$path/psql" && -x "$path/initdb" && -x "$path/postgres") {
        $PG_BIN = $path;
        last;
    }
}
die "PostgreSQL binaries not found in PATH. Please ensure psql, initdb, and postgres are available.\n"
    unless $PG_BIN;

sub pg_bin { return $PG_BIN }

my $pg_major;
sub pg_major {
    return $pg_major if defined $pg_major;
    my $v = `"$PG_BIN/pg_config" --version`;
    ($pg_major) = $v =~ /PostgreSQL\s+(\d+)/;
    return $pg_major;
}

# The test name is the script's basename: "110_sub_create" for
# "t/110_sub_create.pl".  Its leading number drives the port range.
my $TEST_NAME = basename($0, '.pl');
sub test_name { return $TEST_NAME }

# Tier the test belongs to, read from the "# tier: pr|daily|weekly" header
# that gen-schedules also uses.  Returns undef when the header is missing.
sub test_tier {
    open(my $fh, '<', $0) or return undef;
    while (my $line = <$fh>) {
        last if $. > 20;
        return $1 if $line =~ /^#\s*tier:\s*(pr|daily|weekly)\s*$/;
    }
    return undef;
}

# Ports.  Each test owns a block of PORTS_PER_TEST ports starting at
# PORT_BASE + number * PORTS_PER_TEST, so no two tests can collide and the
# whole suite can run under prove -j.  Primaries take the low end of the
# block and physical standbys the high end.  SPOCK_TEST_PORT_BASE moves the
# whole suite when the default range is in use on a machine.
my $PORTS_PER_TEST = 20;
my $PORT_BASE      = $ENV{SPOCK_TEST_PORT_BASE} // 10000;
my ($TEST_NUMBER)  = $TEST_NAME =~ /^(\d+)/;
$TEST_NUMBER //= 999;
my $FIRST_PORT = $PORT_BASE + $TEST_NUMBER * $PORTS_PER_TEST;
die "port block for $TEST_NAME starts above 65535; lower SPOCK_TEST_PORT_BASE\n"
    if $FIRST_PORT + $PORTS_PER_TEST > 65535;

# Data directories.  Everything a test writes to disk goes under its own
# root, which destroy_cluster() removes.  SPOCK_TEST_TMPDIR moves the root.
my $TMP_ROOT = $ENV{SPOCK_TEST_TMPDIR} // '/tmp/spock_tap';
my $TEST_DIR = "$TMP_ROOT/$TEST_NAME";

# Logs.  TESTLOGDIR from the environment, else logs/ under the current
# directory.  Absolute either way: PostgreSQL resolves a relative
# log_directory against the data directory, Perl against the cwd.
my $LOG_DIR = File::Spec->rel2abs($ENV{TESTLOGDIR} // 'logs');
eval { make_path($LOG_DIR) };
my $LOG_FILE = $ENV{SPOCKTEST_LOG_FILE} // "${LOG_DIR}/${TEST_NAME}.log";

# Redirect STDERR (Perl and children) to the per-test log.
{
    open my $stderr_log, '>>', $LOG_FILE or die "Cannot open log $LOG_FILE: $!";
    select((select($stderr_log), $| = 1)[0]);
    open STDERR, '>>&', $stderr_log or die "Cannot dup STDERR: $!";
}

$ENV{PATH}         = "$PG_BIN:$ENV{PATH}";
$ENV{PSQLRC}       = '/dev/null';
$ENV{PSQL_HISTORY} = '/dev/null';
$ENV{PGHOST}       = $HOST;

# Cluster state
my $nodes_created = 0;
my $node_count    = 0;
my @node_ports    = ();
my @node_datadirs = ();
my %node_running  = ();   # index => 1 while a postmaster is up
my %standbys      = ();   # name => { port, datadir, primary, slot }
my $next_standby  = 0;

sub get_test_config {
    return {
        node_count    => $node_count,
        node_ports    => \@node_ports,
        node_datadirs => \@node_datadirs,
        host          => $HOST,
        db_name       => $DB_NAME,
        db_user       => $DB_USER,
        db_password   => $DB_PASSWORD,
        pg_bin        => $PG_BIN,
        log_dir       => $LOG_DIR,
        log_file      => $LOG_FILE,
        test_name     => $TEST_NAME,
        test_dir      => $TEST_DIR,
        first_port    => $FIRST_PORT,
    };
}

# A directory under the test's own root for dumps, backups and the like.
# Created on first use, removed with the cluster.
sub scratch_dir {
    my ($sub) = @_;
    my $dir = defined $sub ? "$TEST_DIR/$sub" : "$TEST_DIR/scratch";
    make_path($dir) unless -d $dir;
    return $dir;
}

# ---------------------------------------------------------------------------
# Shell
# ---------------------------------------------------------------------------

sub _run_cmd_logged_wait {
    my (@cmd) = @_;
    my $pid = fork();
    die "fork() failed" unless defined $pid;
    if ($pid == 0) {
        open my $logfh, '>>', $LOG_FILE or die "Cannot open log $LOG_FILE: $!";
        open STDOUT, '>&', $logfh or die $!;
        open STDERR, '>&', $logfh or die $!;
        exec @cmd;
        exit 127;
    }
    waitpid($pid, 0);
    return ($? >> 8);
}

# Run a command; die on failure.
sub system_or_bail {
    my @cmd = @_;
    my $rc = _run_cmd_logged_wait(@cmd);
    die "Command failed with exit code $rc: @cmd" if $rc != 0;
}

# Run a command that may fail; return true on success.
sub system_maybe {
    my @cmd = @_;
    return _run_cmd_logged_wait(@cmd) == 0;
}

# Run a command as a test.
sub command_ok {
    my ($cmd, $name) = @_;
    my $rc = _run_cmd_logged_wait(@$cmd);
    if ($rc == 0) {
        pass($name);
        return 1;
    }
    fail("$name: Command failed with exit code $rc");
    return 0;
}

# ---------------------------------------------------------------------------
# Node addressing
# ---------------------------------------------------------------------------

# The standby record when $node is the name of a standby made by
# create_standby(), undef when it is a node number.
sub _standby_of {
    my ($node) = @_;
    return undef if !defined $node || $node =~ /^\d+$/;
    return $standbys{$node} // die "unknown standby $node";
}

sub node_port {
    my ($node_num) = @_;
    if (my $sb = _standby_of($node_num)) { return $sb->{port} }
    return $node_ports[$node_num - 1] // ($FIRST_PORT + $node_num - 1);
}

sub node_datadir {
    my ($node_num) = @_;
    if (my $sb = _standby_of($node_num)) { return $sb->{datadir} }
    return $node_datadirs[$node_num - 1] // "$TEST_DIR/n$node_num";
}

sub node_name {
    my ($node_num) = @_;
    return "n$node_num";
}

# libpq connection string for node $node_num, as spock.node_create() and
# spock.sub_create() take it.
sub node_conninfo {
    my ($node_num) = @_;
    return _conninfo(node_port($node_num));
}

sub _conninfo {
    my ($port) = @_;
    return "host=$HOST dbname=$DB_NAME port=$port user=$DB_USER password=$DB_PASSWORD";
}

# ---------------------------------------------------------------------------
# Running SQL
# ---------------------------------------------------------------------------

# Run SQL on a node and return (rc, stdout, stderr).  Never dies, so a test
# can check the error text of a statement that is expected to fail.
sub psql_port {
    my ($port, $sql, %opt) = @_;
    my $db   = $opt{db} // $DB_NAME;
    my $user = $opt{user} // $DB_USER;
    my $bin  = $opt{pg_bin} // $PG_BIN;
    my @cmd = ("$bin/psql", '-X', '-q', '-v', 'ON_ERROR_STOP=1',
               '-h', $HOST, '-p', $port, '-d', $db, '-U', $user);
    push @cmd, '-A', '-t' unless $opt{aligned};
    push @cmd, @{ $opt{extra} } if $opt{extra};

    # The SQL goes in on stdin from a file, so multi-statement scripts and
    # psql meta-commands work and nothing passes through a shell.
    my $dir = scratch_dir('psql');
    my ($in, $out, $err) = map { "$dir/$_.$$" } qw(in out err);
    open(my $ifh, '>', $in) or die "cannot write $in: $!";
    print $ifh $sql, "\n";
    close($ifh);

    my $pid = fork();
    die "fork() failed" unless defined $pid;
    if ($pid == 0) {
        open STDIN,  '<', $in  or die $!;
        open STDOUT, '>', $out or die $!;
        open STDERR, '>', $err or die $!;
        exec @cmd;
        exit 127;
    }
    waitpid($pid, 0);
    my $rc = $? >> 8;
    my $stdout = _slurp($out);
    my $stderr = _slurp($err);
    unlink $in, $out, $err;
    chomp $stdout;
    chomp $stderr;
    _log("psql(port $port) rc=$rc: $sql\n"
         . (length $stdout ? substr($stdout, 0, 4000) . "\n" : '')
         . (length $stderr ? $stderr . "\n" : ''));
    return wantarray ? ($rc, $stdout, $stderr) : $rc;
}

sub psql_port_or_bail {
    my ($port, $sql, %opt) = @_;
    my ($rc, $out, $err) = psql_port($port, $sql, %opt);
    die "psql on port $port failed (rc=$rc): $sql\n$err\n" if $rc != 0;
    return $out;
}

# Run SQL on node $node_num; returns (rc, stdout, stderr) in list context,
# rc in scalar context.
sub psql {
    my ($node_num, $sql, %opt) = @_;
    return psql_port(node_port($node_num), $sql, %opt);
}

# Run SQL on a node and die on failure.  Returns stdout.
sub psql_or_bail {
    my ($node_num, $sql, %opt) = @_;
    return psql_port_or_bail(node_port($node_num), $sql, %opt);
}

# Run SQL as a test that must succeed.
sub psql_ok {
    my ($node_num, $sql, $name) = @_;
    my ($rc, $out, $err) = psql($node_num, $sql);
    ok($rc == 0, $name) or diag($err);
    return $out;
}

# Run SQL as a test that must fail, optionally matching the error text.
sub psql_fails {
    my ($node_num, $sql, $pattern, $name) = @_;
    my ($rc, $out, $err) = psql($node_num, $sql);
    if (!defined $name) { $name = $pattern; $pattern = undef }
    if ($rc == 0) {
        fail("$name (statement succeeded)");
        return 0;
    }
    if (defined $pattern) {
        like($err, $pattern, $name);
    } else {
        pass($name);
    }
    return 1;
}

# Output of a query with leading/trailing whitespace of each line kept
# (historic behaviour of run_on_node).
sub run_on_node {
    my ($node_num, $sql) = @_;
    my ($rc, $out) = psql($node_num, $sql);
    return $out;
}

# Single value of a query, with all whitespace removed.
sub scalar_query {
    my ($node_num, $sql) = @_;
    my $out = run_on_node($node_num, $sql);
    $out = '' unless defined $out;
    $out =~ s/\s+//g;
    return $out;
}

# Rows of a query as a list of arrayrefs (unaligned, '|' separated).
sub query_rows {
    my ($node_num, $sql) = @_;
    my ($rc, $out) = psql($node_num, $sql);
    return () if $rc != 0 || $out eq '';
    return map { [ split /\|/, $_, -1 ] } split /\n/, $out;
}

# Start psql on node $node_num with $sql on stdin and return at once, for a
# statement that blocks (sub_wait_for_sync(), pause_apply_workers(), a
# CALL with a timeout, a commit waiting for a synchronous standby) while
# the test drives the other side.  Returns a handle for
# psql_background_wait().  Options as psql_port().
my $background_seq = 0;

sub psql_background {
    my ($node_num, $sql, %opt) = @_;
    my $port = node_port($node_num);
    my $db   = $opt{db} // $DB_NAME;
    my $user = $opt{user} // $DB_USER;
    my @cmd = ("$PG_BIN/psql", '-X', '-q', '-v', 'ON_ERROR_STOP=1',
               '-h', $HOST, '-p', $port, '-d', $db, '-U', $user);
    push @cmd, '-A', '-t' unless $opt{aligned};

    my $dir = scratch_dir('psql');
    my $tag = "bg$$." . ++$background_seq;
    my ($in, $out, $err) = map { "$dir/$tag.$_" } qw(in out err);
    open(my $ifh, '>', $in) or die "cannot write $in: $!";
    print $ifh $sql, "\n";
    close($ifh);

    my $pid = fork();
    die "fork() failed" unless defined $pid;
    if ($pid == 0) {
        open STDIN,  '<', $in  or die $!;
        open STDOUT, '>', $out or die $!;
        open STDERR, '>', $err or die $!;
        exec @cmd;
        exit 127;
    }
    _log("psql_background(port $port) pid $pid: $sql\n");
    return { pid => $pid, port => $port, in => $in, out => $out, err => $err };
}

# Collect a background psql started by psql_background().  With no
# $timeout it waits for psql to finish.  With $timeout it waits at most
# that many seconds, so a test can check that a statement is still
# blocked, then free it (reload a setting, resume a standby) and wait
# again; a child still running is left alone.
#
# Returns (rc, stdout, stderr) in list context once psql has exited, or
# the empty list while it is still running.  In scalar context returns 1
# when psql exited with status 0 and 0 when it failed or is still running.
sub psql_background_wait {
    my ($h, $timeout) = @_;
    my $got;
    if (defined $timeout) {
        for (1 .. $timeout * $POLL_PER_SECOND) {
            $got = waitpid($h->{pid}, 1);    # WNOHANG
            last if $got == $h->{pid} || $got == -1;
            usleep($POLL_INTERVAL_US);
        }
        if (!defined $got || ($got != $h->{pid} && $got != -1)) {
            _log("psql_background(port $h->{port}) pid $h->{pid} still running after ${timeout}s\n");
            return wantarray ? () : 0;
        }
    } else {
        waitpid($h->{pid}, 0);
    }
    my $rc = $? >> 8;
    my $stdout = _slurp($h->{out});
    my $stderr = _slurp($h->{err});
    unlink $h->{in}, $h->{out}, $h->{err};
    chomp $stdout;
    chomp $stderr;
    _log("psql_background(port $h->{port}) pid $h->{pid} rc=$rc\n"
         . (length $stdout ? substr($stdout, 0, 4000) . "\n" : '')
         . (length $stderr ? $stderr . "\n" : ''));
    return wantarray ? ($rc, $stdout, $stderr) : ($rc == 0 ? 1 : 0);
}

# An interactive psql session on node $node_num: a write handle whose
# statements run as they are written, so a test can hold a lock or keep a
# transaction open while it drives other sessions and nodes.  Output is
# discarded and errors go to the test log.  Closing the handle ends the
# session; an open transaction is then rolled back.
#
#   my $s = psql_session(1);
#   print $s "BEGIN;\nLOCK TABLE t IN SHARE MODE;\n";
#   ...
#   print $s "COMMIT;\n";
#   close($s);
sub psql_session {
    my ($node_num, %opt) = @_;
    my $db   = $opt{db} // $DB_NAME;
    my $user = $opt{user} // $DB_USER;
    open(my $fh, '|-', "$PG_BIN/psql", '-X', '-q', '-h', $HOST,
         '-p', node_port($node_num), '-U', $user, '-d', $db, '-o', '/dev/null')
        or die "cannot start psql on n$node_num: $!";
    $fh->autoflush(1);
    return $fh;
}

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

# Append lines to a node's postgresql.conf.  Takes effect on next
# restart_node() or reload_node().
sub append_conf {
    my ($node_num, $text) = @_;
    my $path = node_datadir($node_num) . "/postgresql.conf";
    open(my $fh, '>>', $path) or die "Cannot open $path: $!";
    print $fh "\n$text\n";
    close($fh);
}

# ALTER SYSTEM SET name = value, then reload (default) or restart.
#   set_guc(1, 'spock.exception_behaviour', 'transdiscard');
#   set_guc(1, 'shared_preload_libraries', 'spock, injection_points', restart => 1);
sub set_guc {
    my ($node_num, $name, $value, %opt) = @_;
    my $quoted = $value =~ /^-?\d+(\.\d+)?$|^(on|off|true|false)$/i
        ? $value : "'" . ($value =~ s/'/''/gr) . "'";
    psql_or_bail($node_num, "ALTER SYSTEM SET $name = $quoted");
    if ($opt{restart}) { restart_node($node_num) }
    elsif (!$opt{no_reload}) { reload_node($node_num) }
}

sub reset_guc {
    my ($node_num, $name, %opt) = @_;
    psql_or_bail($node_num, "ALTER SYSTEM RESET $name");
    if ($opt{restart}) { restart_node($node_num) }
    elsif (!$opt{no_reload}) { reload_node($node_num) }
}

# Return the output_plugin_libraries line a node needs, or '' if the server
# does not have that GUC.  An unrecognised parameter in postgresql.conf stops
# the postmaster, and the GUC is absent from servers predating the security
# fix that introduced it.  A bindir argument serves the upgrade tests, which
# run against more than one installation.  A probe that cannot run is a
# broken install and dies rather than returning ''.
my %output_plugin_libraries_cache;

sub output_plugin_libraries_conf {
    my ($bin) = @_;
    $bin = $PG_BIN unless defined $bin && length $bin;
    return $output_plugin_libraries_cache{$bin}
        if exists $output_plugin_libraries_cache{$bin};

    my $described = `"$bin/postgres" --describe-config 2>/dev/null`;
    die "could not run $bin/postgres --describe-config (wait status $?)\n"
        if $? != 0;

    my $line = $described =~ /^output_plugin_libraries\b/m
        ? "output_plugin_libraries='pgoutput, test_decoding, spock_output'\n"
        : '';
    return $output_plugin_libraries_cache{$bin} = $line;
}

# lolor refuses CREATE EXTENSION unless its library is preloaded, so once
# ensure_lolor() succeeds every cluster created afterwards loads it.
my $preload_lolor = 0;

sub _write_postgresql_conf {
    my ($datadir, $port, %opt) = @_;
    my $logname = $opt{log_filename} // "n$opt{node_num}.log";

    open(my $conf, '>>', "$datadir/postgresql.conf") or die "Cannot open config file: $!";
    print $conf "shared_buffers=256MB\n";
    print $conf "shared_preload_libraries='"
              . ($preload_lolor ? 'spock, lolor' : 'spock') . "'\n";
    print $conf output_plugin_libraries_conf($PG_BIN);
    print $conf "wal_level=logical\n";
    print $conf "max_worker_processes=32\n";
    print $conf "max_wal_senders=20\n";
    print $conf "max_replication_slots=20\n";
    print $conf "spock.enable_ddl_replication=on\n";
    print $conf "spock.include_ddl_repset=on\n";
    print $conf "spock.allow_ddl_from_functions=on\n";
    print $conf "spock.exception_behaviour=sub_disable\n";
    print $conf "spock.conflict_resolution=last_update_wins\n";
    print $conf "track_commit_timestamp=on\n";
    print $conf "spock.exception_replay_queue_size='1MB'\n";
    print $conf "port=$port\n";
    print $conf "listen_addresses='$HOST'\n";
    print $conf "unix_socket_directories=''\n";

    print $conf "logging_collector=on\n";
    print $conf "log_directory='$LOG_DIR'\n";
    print $conf "log_filename='${TEST_NAME}_$logname'\n";
    print $conf "log_rotation_age=1d\n";
    print $conf "log_rotation_size=10MB\n";
    print $conf "log_min_messages=debug1\n";
    print $conf "log_statement=all\n";
    print $conf "log_line_prefix='%m [%p] %q%u@%d '\n";
    print $conf "log_checkpoints=on\n";
    print $conf "log_connections=on\n";
    print $conf "log_disconnections=on\n";
    print $conf "log_lock_waits=on\n";
    print $conf "log_temp_files=0\n";
    print $conf "log_autovacuum_min_duration=0\n";
    print $conf "log_replication_commands=on\n";
    print $conf "log_min_duration_statement=0\n";
    print $conf "$opt{extra_conf}\n" if defined $opt{extra_conf};
    close($conf);
}

# ---------------------------------------------------------------------------
# Node lifecycle
# ---------------------------------------------------------------------------

# Poll pg_isready until the server accepts connections or timeout expires.
sub wait_for_pg_ready {
    my ($host, $port, $bin, $timeout) = @_;
    $host    //= $HOST;
    $bin     //= $PG_BIN;
    $timeout //= 30;
    for (1 .. $timeout * $POLL_PER_SECOND) {
        my $rc = system("$bin/pg_isready -h $host -p $port -d postgres -q 2>/dev/null");
        return 1 if $rc == 0;
        usleep($POLL_INTERVAL_US);
    }
    return 0;
}

sub _pg_ctl {
    my ($datadir, @args) = @_;
    return _run_cmd_logged_wait("$PG_BIN/pg_ctl", '-D', $datadir, '-w', @args);
}

# Start node $node_num (pg_ctl start -w).  Dies if it does not come up.
# Options: options => '-c ...' (server command line), timeout => seconds,
# bin => directory whose pg_ctl and postgres start the node, for a node that
# runs from another install tree (see spock_build_tree); default is the
# install in PATH.
sub start_node {
    my ($node_num, %opt) = @_;
    return start_standby($node_num) if _standby_of($node_num);
    my $datadir = node_datadir($node_num);
    my $port    = node_port($node_num);
    my $bin     = $opt{bin} // $PG_BIN;
    my @o = $opt{options} ? ('-o', $opt{options}) : ();
    my $rc = _run_cmd_logged_wait("$bin/pg_ctl", '-D', $datadir, '-w',
                                  '-l', "$LOG_DIR/${TEST_NAME}_n${node_num}_ctl.log", @o, 'start');
    die "pg_ctl start failed for n$node_num (rc=$rc)" if $rc != 0;
    wait_for_pg_ready($HOST, $port, $PG_BIN, $opt{timeout} // 60)
        or die "n$node_num did not accept connections on port $port";
    $node_running{$node_num - 1} = 1;
    return 1;
}

# Stop node $node_num.  Mode defaults to fast; pass mode => 'immediate' to
# simulate a crash.  Returns true when the postmaster is down.
sub stop_node {
    my ($node_num, %opt) = @_;
    return stop_standby($node_num, %opt) if _standby_of($node_num);
    my $mode = $opt{mode} // 'fast';
    my $rc = _pg_ctl(node_datadir($node_num), '-m', $mode, 'stop');
    delete $node_running{$node_num - 1};
    return $rc == 0;
}

sub restart_node {
    my ($node_num, %opt) = @_;
    stop_node($node_num, mode => $opt{mode} // 'fast');
    return start_node($node_num, %opt);
}

# Crash node $node_num: SIGKILL the postmaster and wait until it is gone.
# Unlike stop_node(mode => 'immediate') no process runs any exit hook, so
# nothing (resource.dat, stats) is written on the way down.  Start it again
# with start_node(), which then goes through crash recovery.
sub kill_node {
    my ($node_num, $timeout) = @_;
    $timeout //= 30;
    my $pidfile = node_datadir($node_num) . "/postmaster.pid";
    open(my $fh, '<', $pidfile) or die "cannot open $pidfile: $!";
    my $pid = <$fh>;
    close($fh);
    chomp $pid;
    die "no postmaster pid in $pidfile" unless $pid =~ /^\d+$/;
    kill 'KILL', $pid;
    for (1 .. $timeout * $POLL_PER_SECOND) {
        last unless kill 0, $pid;
        usleep($POLL_INTERVAL_US);
    }
    die "postmaster $pid of n$node_num still alive after SIGKILL" if kill 0, $pid;
    delete $node_running{$node_num - 1};
    return 1;
}

sub reload_node {
    my ($node_num) = @_;
    psql_or_bail($node_num, "SELECT pg_reload_conf()");
    return 1;
}

# ---------------------------------------------------------------------------
# Cluster
# ---------------------------------------------------------------------------

sub _init_node {
    my ($i, %opt) = @_;
    my $datadir = $node_datadirs[$i];
    my $port    = $node_ports[$i];
    remove_tree($datadir) if -d $datadir;
    system_or_bail "$PG_BIN/initdb", '-A', 'trust', '-D', $datadir;
    system_or_bail 'cp', 'regress-pg_hba.conf', "$datadir/pg_hba.conf"
        if -f 'regress-pg_hba.conf';
    _write_postgresql_conf($datadir, $port, node_num => $i + 1,
                           extra_conf => $opt{extra_conf});
}

# initdb makes the OS user the bootstrap superuser; the regression role
# does not exist until this creates it.
my $OS_USER = getpwuid($<) // $ENV{USER};

sub _setup_node_db {
    my ($i) = @_;
    my $port = $node_ports[$i];
    my %boot = (db => 'postgres', user => $OS_USER);
    psql_port($port, "CREATE USER super SUPERUSER", %boot);
    psql_port($port, "CREATE DATABASE $DB_NAME", %boot);
    psql_port($port, "CREATE USER $DB_USER SUPERUSER", %boot);
    psql_port_or_bail($port, "CREATE EXTENSION IF NOT EXISTS spock");
    psql_port_or_bail($port, "ALTER EXTENSION spock UPDATE");
}

# Create an N-node cluster: initdb, configure, start, create the regression
# database and the spock extension, and register node n<i> on each.
#
#   create_cluster(2);
#   create_cluster(3, 'three nodes up', extra_conf => "spock.foo = on");
#
# Counts as one test (pass) so plans stay predictable.
sub create_cluster {
    my ($num_nodes, $name, %opt) = @_;
    $num_nodes //= 2;
    $name //= "Create $num_nodes-node Spock cluster";
    die "a cluster already exists; call destroy_cluster() first" if $nodes_created;

    $node_count    = $num_nodes;
    @node_ports    = map { $FIRST_PORT + $_ } 0 .. $num_nodes - 1;
    @node_datadirs = map { "$TEST_DIR/n" . ($_ + 1) } 0 .. $num_nodes - 1;

    remove_tree($TEST_DIR) if -d $TEST_DIR;
    make_path($TEST_DIR);
    make_path($LOG_DIR);

    for my $i (0 .. $num_nodes - 1) {
        _init_node($i, %opt);
    }
    $nodes_created = 1;
    for my $i (0 .. $num_nodes - 1) {
        start_node($i + 1);
    }
    for my $i (0 .. $num_nodes - 1) {
        _setup_node_db($i);
        psql_port_or_bail($node_ports[$i],
            "SELECT spock.node_create('n" . ($i + 1) . "', '" . _conninfo($node_ports[$i]) . "')")
            unless $opt{no_spock_nodes};
    }

    pass($name);
    return 1;
}

# Subscribe n<j> to n<i> for every i != j among the first $num_nodes nodes.
# $node_names may be undef (defaults to n1..nN).  Waits for every
# subscription to replicate.
sub cross_wire {
    my ($num_nodes, $node_names, $name) = @_;
    $name //= 'Cross-wire nodes with subscriptions';
    die "No cluster created. Call create_cluster() first." unless $nodes_created;
    $num_nodes //= $node_count;
    $node_names //= [ map { "n$_" } 1 .. $num_nodes ];
    die "Number of nodes cannot exceed cluster size" unless $num_nodes <= $node_count;
    die "Node names array must match number of nodes" unless @$node_names == $num_nodes;

    for my $i (0 .. $num_nodes - 1) {
        for my $j (0 .. $num_nodes - 1) {
            next if $i == $j;
            sub_create($i + 1, "sub_$node_names->[$i]_$node_names->[$j]", $j + 1,
                       wait => 0);
        }
    }
    for my $i (0 .. $num_nodes - 1) {
        psql_or_bail($i + 1,
            "SELECT spock.repset_create('$node_names->[$i]r" . ($i + 1) . "', true, true, true, true)");
    }
    for my $i (0 .. $num_nodes - 1) {
        for my $j (0 .. $num_nodes - 1) {
            next if $i == $j;
            sub_wait($i + 1, "sub_$node_names->[$i]_$node_names->[$j]");
        }
    }
    pass($name);
    return 1;
}

sub cross_wire_first_two {
    my ($name) = @_;
    $name //= 'Cross-wire first 2 nodes (n1 and n2)';
    die "Need at least 2 nodes to cross-wire first two" unless $node_count >= 2;
    sub_create(1, 'sub_n1_n2', 2, wait => 0);
    sub_create(2, 'sub_n2_n1', 1, wait => 0);
    sub_wait(1, 'sub_n1_n2');
    sub_wait(2, 'sub_n2_n1');
    pass($name);
    return 1;
}

# Tear everything down: subscriptions, nodes, standbys, postmasters, and the
# test's directory.  Safe to call more than once; always counts as one pass
# when a cluster existed.
sub destroy_cluster {
    my ($name) = @_;
    $name //= 'Destroy multi-node Spock cluster';
    return 1 unless $nodes_created;

    for my $sb (keys %standbys) {
        stop_standby($sb);
    }
    for my $i (0 .. $node_count - 1) {
        next unless $node_running{$i};
        psql($i + 1,
            "SELECT sub_name, sub_origin, sub_target FROM spock.subscription s, " .
            "LATERAL spock.sub_drop(s.sub_name)");
        psql($i + 1, "SELECT spock.node_drop('n" . ($i + 1) . "')");
    }
    for my $i (0 .. $node_count - 1) {
        _pg_ctl($node_datadirs[$i], '-m', 'immediate', 'stop');
    }
    remove_tree($TEST_DIR) if -d $TEST_DIR && !$ENV{SPOCK_TEST_KEEP};

    $nodes_created = 0;
    $node_count    = 0;
    @node_ports    = ();
    @node_datadirs = ();
    %node_running  = ();
    %standbys      = ();

    pass($name);
    return 1;
}

# ---------------------------------------------------------------------------
# Physical standby
# ---------------------------------------------------------------------------

# Build a streaming standby of node $primary with pg_basebackup and start
# it.  Returns the standby name.  Options:
#   name      standby name (default sb<N>), also the physical slot name
#   slot      0 to stream without a slot (default 1: create slot "<name>")
#   conf      extra postgresql.conf lines
#   start     0 to leave it stopped
#   primary_conninfo
#             keywords added to primary_conninfo, which otherwise names
#             only host, port and user: 'dbname=regression' for slot sync
#             on PG17+, 'application_name=sb1' for synchronous_standby_names
#
#   my $sb = create_standby(1, name => 'sb1');
#   psql_port(standby_port($sb), "SELECT pg_is_in_recovery()");
#   scalar_query($sb, "SELECT pg_is_in_recovery()");   # the same
sub create_standby {
    my ($primary, %opt) = @_;
    die "No cluster created" unless $nodes_created;
    my $name    = $opt{name} // 'sb' . ++$next_standby;
    my $port    = $FIRST_PORT + $PORTS_PER_TEST - 1 - scalar(keys %standbys);
    my $datadir = "$TEST_DIR/$name";
    my $pport   = node_port($primary);
    my $slot    = ($opt{slot} // 1) ? $name : undef;

    psql_or_bail($primary, "SELECT pg_create_physical_replication_slot('$slot')")
        if $slot && scalar_query($primary,
            "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$slot'") eq '0';

    remove_tree($datadir) if -d $datadir;
    system_or_bail("$PG_BIN/pg_basebackup", '-D', $datadir, '-h', $HOST,
                   '-p', $pport, '-U', $DB_USER, '-X', 'stream', '-R', '-c', 'fast',
                   ($slot ? ('-S', $slot) : ()));
    open(my $conf, '>>', "$datadir/postgresql.conf")
        or die "cannot open $datadir/postgresql.conf: $!";
    print $conf "\n# ---- standby overrides ----\n";
    print $conf "port = $port\n";
    print $conf "hot_standby = on\n";
    print $conf "primary_slot_name = '$slot'\n" if $slot;
    print $conf "log_filename = '${TEST_NAME}_$name.log'\n";
    print $conf "$opt{conf}\n" if defined $opt{conf};
    close($conf);
    open(my $aconf, '>>', "$datadir/postgresql.auto.conf")
        or die "cannot open $datadir/postgresql.auto.conf: $!";
    print $aconf "primary_conninfo = 'host=$HOST port=$pport user=$DB_USER"
               . (defined $opt{primary_conninfo} ? " $opt{primary_conninfo}" : '')
               . "'\n";
    close($aconf);

    $standbys{$name} = { port => $port, datadir => $datadir,
                         primary => $primary, slot => $slot, running => 0 };
    start_standby($name) unless defined $opt{start} && !$opt{start};
    return $name;
}

sub start_standby {
    my ($name) = @_;
    my $sb = $standbys{$name} or die "unknown standby $name";
    my $rc = _pg_ctl($sb->{datadir}, '-l', "$LOG_DIR/${TEST_NAME}_${name}_ctl.log", 'start');
    die "pg_ctl start failed for standby $name (rc=$rc)" if $rc != 0;
    wait_for_pg_ready($HOST, $sb->{port}, $PG_BIN, 60)
        or die "standby $name did not accept connections on port $sb->{port}";
    $sb->{running} = 1;
    return 1;
}

sub stop_standby {
    my ($name, %opt) = @_;
    my $sb = $standbys{$name} or die "unknown standby $name";
    my $rc = _pg_ctl($sb->{datadir}, '-m', $opt{mode} // 'fast', 'stop');
    $sb->{running} = 0;
    return $rc == 0;
}

sub promote_standby {
    my ($name) = @_;
    my $sb = $standbys{$name} or die "unknown standby $name";
    my $rc = _pg_ctl($sb->{datadir}, 'promote');
    die "pg_ctl promote failed for standby $name (rc=$rc)" if $rc != 0;
    return 1;
}

sub standby_port    { my $sb = $standbys{$_[0]} or die "unknown standby $_[0]"; $sb->{port} }
sub standby_datadir { my $sb = $standbys{$_[0]} or die "unknown standby $_[0]"; $sb->{datadir} }

# PID of a standby's walreceiver, or '' if none appears before timeout.
# For tests that freeze a standby (SIGSTOP) to hold its feedback back.
sub standby_walreceiver_pid {
    my ($name, $timeout) = @_;
    $timeout //= 30;
    for (1 .. $timeout * $POLL_PER_SECOND) {
        my $pid = scalar_query($name, "SELECT pid FROM pg_stat_wal_receiver");
        return $pid if defined $pid && $pid =~ /^\d+$/;
        usleep($POLL_INTERVAL_US);
    }
    return '';
}

# Wait until standby $name has replayed everything its primary has written
# so far.
sub wait_for_standby_catchup {
    my ($name, $timeout) = @_;
    my $sb  = $standbys{$name} or die "unknown standby $name";
    my $lsn = scalar_query($sb->{primary}, "SELECT pg_current_wal_lsn()");
    return 0 unless defined $lsn && $lsn =~ m{^[0-9A-F]+/[0-9A-F]+$}i;
    return poll_query_until($name,
        "SELECT pg_last_wal_replay_lsn() >= '$lsn'::pg_lsn", 't', $timeout);
}

# ---------------------------------------------------------------------------
# Spock objects
# ---------------------------------------------------------------------------

# Create subscription $sub_name on $node_num pulling from $provider_num.
# Options: repsets (arrayref), sync_structure, sync_data, wait (default 1),
# forward_origins, apply_delay, force_text_transfer, extra (raw SQL args).
sub sub_create {
    my ($node_num, $sub_name, $provider_num, %opt) = @_;
    my $repsets = join(', ', map { "'$_'" }
        @{ $opt{repsets} // ['default', 'default_insert_only', 'ddl_sql'] });
    my $structure = ($opt{sync_structure} // 1) ? 'true' : 'false';
    my $data      = ($opt{sync_data} // 1) ? 'true' : 'false';
    my $sql = "SELECT spock.sub_create('$sub_name', '" . _conninfo(node_port($provider_num))
            . "', ARRAY[$repsets], $structure, $data";
    $sql .= ", $opt{extra}" if defined $opt{extra};
    $sql .= ")";
    psql_or_bail($node_num, $sql);
    sub_wait($node_num, $sub_name, $opt{timeout}) if $opt{wait} // 1;
    return 1;
}

sub sub_drop {
    my ($node_num, $sub_name) = @_;
    psql_or_bail($node_num, "SELECT spock.sub_drop('$sub_name')");
    return 1;
}

# Wait for a subscription to reach status replicating; bail out otherwise.
sub sub_wait {
    my ($node_num, $sub_name, $timeout) = @_;
    $timeout //= 180;
    BAIL_OUT("subscription $sub_name on n$node_num is not replicating after ${timeout}s")
        unless wait_for_sub_status($node_num, $sub_name, 'replicating', $timeout);
    return 1;
}

sub repset_add_table {
    my ($node_num, $repset, $table, %opt) = @_;
    my $sync = ($opt{sync_data} // 0) ? 'true' : 'false';
    psql_or_bail($node_num, "SELECT spock.repset_add_table('$repset', '$table', $sync)");
    return 1;
}

# Recover a subscription that spock.exception_behaviour = sub_disable
# disabled: take the skip LSN from the newest SUB_DISABLE entry in
# spock.exception_log, pass it to sub_alter_skiplsn(), re-enable the
# subscription and wait until it replicates again.  Returns the LSN that was
# skipped, or '' when no SUB_DISABLE entry exists or the subscription does
# not come back within $timeout seconds.
#
#   my $lsn = sub_skip_failed_xact(2, 'sub_n1_n2');
sub sub_skip_failed_xact {
    my ($node_num, $sub_name, $timeout) = @_;
    my $lsn = scalar_query($node_num,
        "SELECT substring(error_message FROM 'skip_lsn = ([0-9A-F]+/[0-9A-F]+)') " .
        "FROM spock.exception_log WHERE operation = 'SUB_DISABLE' " .
        "ORDER BY retry_errored_at DESC LIMIT 1");
    return '' unless defined $lsn && $lsn =~ m{^[0-9A-F]+/[0-9A-F]+$}i;
    psql_or_bail($node_num, "SELECT spock.sub_alter_skiplsn('$sub_name', '$lsn')");
    psql_or_bail($node_num, "SELECT spock.sub_enable('$sub_name')");
    return wait_for_sub_status($node_num, $sub_name, 'replicating', $timeout // 60)
        ? $lsn : '';
}

# ---------------------------------------------------------------------------
# Waiting
# ---------------------------------------------------------------------------

sub wait_for_sub_status {
    my ($node_num, $sub_name, $expected, $timeout) = @_;
    $timeout //= 30;
    for (1 .. $timeout * $POLL_PER_SECOND) {
        my $st = scalar_query($node_num,
            "SELECT status FROM spock.sub_show_status() WHERE subscription_name = '$sub_name'");
        return 1 if defined $st && $st eq $expected;
        usleep($POLL_INTERVAL_US);
    }
    return 0;
}

sub wait_for_exception_log {
    my ($node_num, $where, $timeout) = @_;
    $timeout //= 30;
    for (1 .. $timeout * $POLL_PER_SECOND) {
        my $cnt = scalar_query($node_num,
            "SELECT count(*) FROM spock.exception_log WHERE $where");
        return 1 if defined $cnt && $cnt =~ /^\d+$/ && $cnt >= 1;
        usleep($POLL_INTERVAL_US);
    }
    return 0;
}

# Poll $query on $node_num until it returns $expected (default 't').
sub poll_query_until {
    my ($node_num, $query, $expected, $timeout) = @_;
    $expected //= 't';
    $timeout  //= 30;
    for (1 .. $timeout * $POLL_PER_SECOND) {
        my $got = scalar_query($node_num, $query);
        return 1 if defined $got && $got eq $expected;
        usleep($POLL_INTERVAL_US);
    }
    return 0;
}

# Wait until $table on $node_num has a row matching $where.
sub wait_for_row {
    my ($node_num, $table, $where, $timeout) = @_;
    return poll_query_until($node_num,
        "SELECT count(*) >= 1 FROM $table WHERE $where", 't', $timeout);
}

# Wait until $table on $node_num has exactly $count rows.
sub wait_for_table_count {
    my ($node_num, $table, $count, $timeout) = @_;
    return poll_query_until($node_num,
        "SELECT count(*) FROM $table", "$count", $timeout);
}

# Wait until $to_node has applied everything $from_node has written so far.
# A non-transactional sync_event is decoded after the preceding commit, so
# the origin reaching its LSN means the apply worker finished handle_commit()
# and a plain SELECT then sees whatever $from_node sent.
sub sync_nodes {
    my ($from_node, $to_node, $origin_name, $timeout) = @_;
    $origin_name //= "n$from_node";
    $timeout     //= 30;

    my $lsn = scalar_query($from_node, "SELECT spock.sync_event()");
    return 0 unless defined $lsn && $lsn =~ m{^[0-9A-F]+/[0-9A-F]+$}i;

    my $got = scalar_query($to_node,
        "CALL spock.wait_for_sync_event(NULL, '$origin_name', '$lsn'::pg_lsn, $timeout)");
    return (defined $got && $got eq 't') ? 1 : 0;
}

# ---------------------------------------------------------------------------
# Server logs
# ---------------------------------------------------------------------------

# Path to a node's server log; must agree with _write_postgresql_conf() and
# create_standby().
sub node_logfile {
    my ($node_num) = @_;
    return "$LOG_DIR/${TEST_NAME}_$node_num.log" if _standby_of($node_num);
    return "$LOG_DIR/${TEST_NAME}_n$node_num.log";
}

# Current end of a node's log.  Take this before the action under test, then
# pass it to log_since() or wait_for_log().
sub log_offset {
    my ($node_num) = @_;
    return (-s node_logfile($node_num)) // 0;
}

# A node's log from $offset onward.  Dies when the log cannot be read, since
# an unreadable log would look exactly like one without the pattern.
sub log_since {
    my ($node_num, $offset) = @_;
    my $path = node_logfile($node_num);
    open(my $lf, '<', $path) or die "cannot open $path: $!";
    seek($lf, $offset // 0, 0) or die "cannot seek to $offset in $path: $!";
    local $/;
    my $data = <$lf> // '';
    close($lf);
    return $data;
}

sub wait_for_log {
    my ($node_num, $pattern, $offset, $timeout) = @_;
    $timeout //= 30;
    for (1 .. $timeout * $POLL_PER_SECOND) {
        return 1 if log_since($node_num, $offset) =~ $pattern;
        usleep($POLL_INTERVAL_US);
    }
    return 0;
}

# Number of matches of $pattern in a node's log since $offset.
sub log_matches {
    my ($node_num, $pattern, $offset) = @_;
    my @m = log_since($node_num, $offset) =~ /$pattern/g;
    return scalar @m;
}

# ---------------------------------------------------------------------------
# Workers
# ---------------------------------------------------------------------------

# PID of an apply worker on $node_num, or '' if none appears before timeout.
# Name the subscription whenever a node runs more than one; dies on an
# ambiguous match rather than handing back a pid that belongs to no process.
sub apply_worker_pid {
    my ($node_num, $sub_name, $timeout) = @_;
    $timeout //= 30;

    my $match = "application_name LIKE 'spock apply %'";
    $match .= " AND application_name LIKE '%:' || (SELECT sub_id FROM " .
              "spock.subscription WHERE sub_name = '$sub_name')::text"
        if defined $sub_name;

    my $query = "SELECT string_agg(pid::text, ',' ORDER BY pid) FROM pg_stat_activity " .
                "WHERE datname = current_database() AND $match";

    for (1 .. $timeout * $POLL_PER_SECOND) {
        my $pids = scalar_query($node_num, $query);
        if (defined $pids && $pids ne '') {
            return $pids if $pids =~ /^\d+$/;
            die "node $node_num has more than one apply worker ($pids); "
                . "pass a subscription name to apply_worker_pid()";
        }
        usleep($POLL_INTERVAL_US);
    }
    return '';
}

# Wait until the apply worker of $sub_name on $node_num is a new process
# (its pid differs from $old_pid) and the subscription is replicating again.
# Use after anything that makes the worker restart (sub_alter_options,
# sub_alter_interface, sub_add_repset, ...).  Returns the new pid, or ''
# on timeout.
sub wait_for_apply_worker_restart {
    my ($node_num, $sub_name, $old_pid, $timeout) = @_;
    $timeout //= 60;
    my $query = "SELECT string_agg(pid::text, ',') FROM pg_stat_activity " .
                "WHERE datname = current_database() " .
                "AND application_name LIKE 'spock apply %' " .
                "AND application_name LIKE '%:' || (SELECT sub_id FROM " .
                "spock.subscription WHERE sub_name = '$sub_name')::text";
    for (1 .. $timeout * $POLL_PER_SECOND) {
        my $pid = scalar_query($node_num, $query);
        if (defined $pid && $pid =~ /^\d+$/ && $pid ne ($old_pid // '')) {
            return $pid
                if wait_for_sub_status($node_num, $sub_name, 'replicating', $timeout);
            return '';
        }
        usleep($POLL_INTERVAL_US);
    }
    return '';
}

# PID of the walsender on provider $node_num that streams through $slot_name
# (any streaming walsender when no slot is given), or '' when none appears
# before timeout.  The apply worker connects with application_name set to
# its slot name (spock.subscription.sub_slot_name on the subscriber), which
# is what pg_stat_replication shows.
sub walsender_pid {
    my ($node_num, $slot_name, $timeout) = @_;
    $timeout //= 30;
    my $where = "state = 'streaming'";
    $where .= " AND application_name = '$slot_name'" if defined $slot_name;
    for (1 .. $timeout * $POLL_PER_SECOND) {
        my $pid = scalar_query($node_num,
            "SELECT min(pid) FROM pg_stat_replication WHERE $where");
        return $pid if defined $pid && $pid =~ /^\d+$/;
        usleep($POLL_INTERVAL_US);
    }
    return '';
}

# Terminate the apply worker of $sub_name on $node_num and wait for the
# manager to start a new one.  Returns the new worker's pid.  The way to
# make a worker pick up a changed subscription option or a reloaded GUC.
sub restart_apply_worker {
    my ($node_num, $sub_name, $timeout) = @_;
    $timeout //= 60;
    my $old = apply_worker_pid($node_num, $sub_name);
    die "no apply worker for $sub_name on n$node_num" unless $old =~ /^\d+$/;
    psql_or_bail($node_num, "SELECT pg_terminate_backend($old)");
    for (1 .. $timeout * $POLL_PER_SECOND) {
        my $new = apply_worker_pid($node_num, $sub_name, 1);
        return $new if $new =~ /^\d+$/ && $new ne $old;
        usleep($POLL_INTERVAL_US);
    }
    die "apply worker for $sub_name on n$node_num did not restart in ${timeout}s";
}

# ---------------------------------------------------------------------------
# Zodan
# ---------------------------------------------------------------------------

# The repository this suite belongs to: this file is tests/tap/t/SpockTest.pm.
my $REPO_ROOT = File::Spec->rel2abs(
    File::Spec->catdir(dirname(__FILE__), '..', '..', '..'));
sub repo_root { return $REPO_ROOT }

my $ZODAN_DIR = "$REPO_ROOT/samples/Z0DAN";

# Install dblink and the zodan procedures (zodan.sql and zodremove.sql) on
# node $node_num.  create_cluster() registers a spock node on every node;
# blank => 1 drops that registration first, which is how a node looks
# before add_node is run on it.
sub zodan_load {
    my ($node_num, %opt) = @_;
    psql_or_bail($node_num, "SELECT spock.node_drop('" . node_name($node_num) . "')")
        if $opt{blank};
    psql_or_bail($node_num, "CREATE EXTENSION IF NOT EXISTS dblink");
    psql_or_bail($node_num, "\\i $ZODAN_DIR/zodan.sql");
    psql_or_bail($node_num, "\\i $ZODAN_DIR/zodremove.sql");
    return 1;
}

# CALL spock.add_node() on node $new so that it joins the cluster through
# node $src.  Returns (rc, stdout, stderr); the procedure's NOTICE lines are
# in stderr.  Options: verb (default 1), src_dsn and new_dsn to override the
# connection strings, extra => raw SQL appended to the argument list,
# pre_sql => SQL run in the same session before the CALL (SET ...).
sub zodan_add_node {
    my ($new, $src, %opt) = @_;
    my $verb = ($opt{verb} // 1) ? 'true' : 'false';
    my $sql = defined $opt{pre_sql} ? "$opt{pre_sql};\n" : '';
    $sql .= "CALL spock.add_node("
          . "src_node_name := '" . node_name($src) . "', "
          . "src_dsn := '" . ($opt{src_dsn} // node_conninfo($src)) . "', "
          . "new_node_name := '" . node_name($new) . "', "
          . "new_node_dsn := '" . ($opt{new_dsn} // node_conninfo($new)) . "', "
          . "verb := $verb"
          . (defined $opt{extra} ? ", $opt{extra}" : '') . ")";
    return psql($new, $sql);
}

# CALL spock.remove_node() on node $node_num, which zodan requires to be the
# node being removed.  Returns (rc, stdout, stderr).
sub zodan_remove_node {
    my ($node_num, %opt) = @_;
    my $verb = ($opt{verb} // 1) ? 'true' : 'false';
    return psql($node_num, "CALL spock.remove_node("
        . "target_node_name := '" . node_name($node_num) . "', "
        . "target_node_dsn := '" . node_conninfo($node_num) . "', "
        . "verbose_mode := $verb)");
}

# ---------------------------------------------------------------------------
# Spock builds from other git refs (upgrade and mixed-version tests)
# ---------------------------------------------------------------------------

# Output of a command run without a shell, chomped; '' on failure.
sub _capture {
    my (@cmd) = @_;
    open(my $fh, '-|', @cmd) or return '';
    my $out = do { local $/; <$fh> } // '';
    close($fh);
    chomp $out;
    return $out;
}

# Resolve HEAD, a branch, a tag or a commit id in the repository to
# (commit id, ref to fetch).  A branch is taken from origin when the
# checkout tracks it there (a local branch of the same name may be stale),
# else from the local branches or tags, and in a shallow CI checkout it is
# fetched from origin first.  Returns an empty list when nothing resolves.
sub _resolve_ref {
    my ($git_ref) = @_;
    my @git = ('git', '-C', $REPO_ROOT);
    my $is_sha = $git_ref =~ /^[0-9a-f]{7,40}$/;
    my @candidates = $git_ref eq 'HEAD' ? ('HEAD')
        : $is_sha ? ($git_ref)
        : ("refs/remotes/origin/$git_ref", "refs/heads/$git_ref", "refs/tags/$git_ref");
    for my $attempt (1, 2) {
        for my $ref (@candidates) {
            my $commit = _capture(@git, 'rev-parse', '--verify', '--quiet', "$ref^{commit}");
            return ($commit, $ref =~ m{^refs/} ? $ref : $commit) if $commit;
        }
        last if $attempt == 2 || $git_ref eq 'HEAD';
        if ($is_sha) {
            system_maybe(@git, 'fetch', '--quiet', '--no-tags', '--depth=1', 'origin', $git_ref);
        } else {
            system_maybe(@git, 'fetch', '--quiet', '--no-tags', '--depth=1', 'origin',
                         "+refs/heads/$git_ref:refs/remotes/origin/$git_ref")
            or system_maybe(@git, 'fetch', '--quiet', '--depth=1', 'origin',
                            "+refs/tags/$git_ref:refs/tags/$git_ref");
        }
    }
    return ();
}

# Build spock at $git_ref into its own copy of the PostgreSQL install whose
# binaries are in PATH, under $SPOCK_TEST_TMPDIR/spock_build/pg<major>_<name>,
# and return that copy's bin directory.  PostgreSQL finds lib/ and share/
# relative to its binary, so a node started with that tree's pg_ctl
# (start_node(n, bin => ...)) runs that spock, like a separate install on
# another host.  The tree is kept between runs and rebuilt only when the
# ref resolves to another commit.
#
# Returns '' when the ref cannot be built here: on PostgreSQL 18 and later
# spock needs check_simple_rowfilter_expr(), which core declares static;
# refs before src/compat carried a copy relied on the patch
# pg<major>-035-row-filter-check to export it, so such a ref builds only
# on a server carrying that patch.  Dies when the build itself fails
# (output in the per-test log).
sub spock_build_tree {
    my ($git_ref, $name) = @_;
    die "spock_build_tree: name must be a plain word" unless $name =~ /^\w+$/;
    my $major = pg_major();
    my $tree  = "$TMP_ROOT/spock_build/pg${major}_${name}";
    my $src   = "$TMP_ROOT/spock_build/src_pg${major}_${name}";
    my $stamp = "$tree/.spock_commit";

    my ($commit, $fetch_ref) = _resolve_ref($git_ref);
    die "cannot resolve git ref '$git_ref' in $REPO_ROOT" unless $commit;

    if ($major >= 18) {
        my $incdir = _capture("$PG_BIN/pg_config", '--includedir-server');
        my $header = _slurp("$incdir/commands/publicationcmds.h");
        unless ($header =~ /\bcheck_simple_rowfilter_expr\s*\(/) {
            my @compat = split /\n/, _capture('git', '-C', $REPO_ROOT, 'ls-tree',
                                              '--name-only', $commit, "src/compat/$major/");
            my $has_copy = 0;
            for my $file (grep { /\.c$/ } @compat) {
                $has_copy = 1
                    if _capture('git', '-C', $REPO_ROOT, 'show', "$commit:$file")
                       =~ /^check_simple_rowfilter_expr\(/m;
            }
            return '' unless $has_copy;
        }
    }

    if (-f $stamp && _slurp($stamp) =~ /^\Q$commit\E$/m) {
        _log("spock_build_tree: $name already built from $git_ref ($commit) in $tree\n");
        return "$tree/bin";
    }

    my $pghome = dirname($PG_BIN);
    _log("spock_build_tree: building spock $name from $git_ref ($commit) into $tree\n");
    remove_tree($tree) if -d $tree;
    remove_tree($src)  if -d $src;
    make_path("$TMP_ROOT/spock_build");

    # A full copy of the install, minus the spock it carries.
    system_or_bail('cp', '-a', $pghome, $tree);
    my $libdir   = _capture("$tree/bin/pg_config", '--pkglibdir');
    my $sharedir = _capture("$tree/bin/pg_config", '--sharedir');
    unlink glob("$libdir/spock*.so"), glob("$libdir/spock*.dylib"),
           glob("$sharedir/extension/spock*");

    # Not a clone of the checkout: a detached or shallow checkout has no
    # branch to clone.  Fetch the resolved ref into an empty repository and
    # check out the exact commit.
    system_or_bail('git', 'init', '--quiet', $src);
    system_or_bail('git', '-C', $src, 'fetch', '--quiet', $REPO_ROOT, $fetch_ref);
    system_or_bail('git', '-C', $src, 'checkout', '--quiet', $commit);
    {
        # Flags of an outer make (make check_prove) must not reach this one.
        local %ENV = %ENV;
        delete @ENV{qw(MAKEFLAGS MAKELEVEL MFLAGS)};
        system_or_bail('make', '-C', $src, "PG_CONFIG=$tree/bin/pg_config");
        system_or_bail('make', '-C', $src, 'install', "PG_CONFIG=$tree/bin/pg_config");
    }
    open(my $fh, '>', $stamp) or die "cannot write $stamp: $!";
    print $fh "$commit\n";
    close($fh);
    return "$tree/bin";
}

# ---------------------------------------------------------------------------
# Extras
# ---------------------------------------------------------------------------

# Build and install the lolor extension if it is not already present.
# Returns true when lolor is available; callers should skip_all when it
# returns false.  Must be called before create_cluster().
sub ensure_lolor {
    my $sharedir = `$PG_BIN/pg_config --sharedir`;
    chomp $sharedir;
    return $preload_lolor = 1
        if $sharedir && -f "$sharedir/extension/lolor.control";

    my $build = "$TMP_ROOT/lolor_build";
    my $log   = "$LOG_DIR/lolor_build.log";
    my $repo  = 'https://github.com/pgEdge/lolor.git';

    # Build the newest released lolor (highest vN.N.N tag), not main.
    my $tag = `git ls-remote --tags --refs $repo 2>> '$log' | awk -F/ '{print \$NF}' | grep -E '^v[0-9]+(\\.[0-9]+)*\$' | sort -V | tail -1`;
    chomp $tag;
    return 0 unless $tag =~ /^v[0-9][0-9.]*$/;

    remove_tree($build) if -d $build;
    make_path($TMP_ROOT);
    my $rc = system("git clone --depth 1 --branch $tag $repo $build >> '$log' 2>&1");
    return 0 if $rc != 0;
    $rc = system("make -C $build USE_PGXS=1 PG_CONFIG='$PG_BIN/pg_config' install >> '$log' 2>&1");
    return 0 if $rc != 0;
    return $preload_lolor =
        ($sharedir && -f "$sharedir/extension/lolor.control") ? 1 : 0;
}

# True when the server's injection_points test module is installed, which
# it is only for a server configured with --enable-injection-points.  Tests
# that need it call plan skip_all otherwise.
sub injection_points_available {
    my $pkglibdir = `"$PG_BIN/pg_config" --pkglibdir`;
    chomp $pkglibdir;
    return 1 if -e "$pkglibdir/injection_points.so"
             || -e "$pkglibdir/injection_points.dylib";
    return 0;
}

# ---------------------------------------------------------------------------
# Internals
# ---------------------------------------------------------------------------

sub _slurp {
    my ($path) = @_;
    open(my $fh, '<', $path) or return '';
    local $/;
    my $d = <$fh> // '';
    close($fh);
    return $d;
}

sub _log {
    my ($msg) = @_;
    open(my $fh, '>>', $LOG_FILE) or return;
    print $fh $msg;
    close($fh);
}

END {
    destroy_cluster() if $nodes_created;
}

1;
