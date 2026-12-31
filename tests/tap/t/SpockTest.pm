package SpockTest;

use strict;
use warnings;
use Exporter 'import';
use Test::More;
use TAP::Formatter::Color;
use TAP::Harness;
use File::Path qw(make_path remove_tree);
use File::Basename;
use File::Spec;
use Time::HiRes qw(usleep);
use Cwd;

our @EXPORT_OK = qw(
    create_cluster
    cross_wire
    destroy_cluster
    system_or_bail
    command_ok
    system_maybe
    get_test_config
    scalar_query
    psql_or_bail
    wait_for_sub_status
    wait_for_exception_log
    wait_for_pg_ready
    ensure_lolor
    output_plugin_libraries_conf
    node_logfile
    log_offset
    log_since
    wait_for_log
    poll_query_until
    sync_nodes
    apply_worker_pid
    track_child
    track_datadir
    teardown_joined_node
);

# Test configuration
my $BASE_PORT = '5441';
my $HOST = '127.0.0.1';
my $DB_NAME = 'regression';
my $DB_USER = 'regression';
my $DB_PASSWORD = 'regression';

# Poll every 0.1s, as PostgreSQL::Test does, rather than every second.  Most
# of what the wait_* helpers below watch for lands in well under a second, so
# the coarser interval was mostly dead time.
my $POLL_INTERVAL_US = 100_000;
my $POLL_PER_SECOND  = 10;

# PostgreSQL binary paths - get from PATH
my $PG_BIN = '';
sub {
    # Try to find PostgreSQL binaries in PATH
    for my $path (split(':', $ENV{PATH})) {
        if (-x "$path/psql" && -x "$path/initdb" && -x "$path/postgres") {
            $PG_BIN = $path;
            last;
        }
    }
    die "PostgreSQL binaries not found in PATH. Please ensure psql, initdb, and postgres are available." unless $PG_BIN;
}->();

# Logging - derive test name from script filename
my $test_name = basename($0, '.pl');  # e.g., "001_basic" from "t/001_basic.pl"
# Use TESTLOGDIR from the environment, else logs/ under the current directory.
#
# Absolute either way.  create_postgresql_conf() feeds this to log_directory,
# and PostgreSQL resolves a relative log_directory against the data directory
# while Perl resolves it against the current directory -- so a relative value
# sends the server's log somewhere the test does not look for it.  Only
# run_tests.sh and the make target export TESTLOGDIR; running one test with
# plain "prove t/NNN_name.pl" does not, and used to land on a relative "logs".
my $LOG_DIR = File::Spec->rel2abs($ENV{TESTLOGDIR} // 'logs');
eval { make_path($LOG_DIR) };
my $LOG_FILE = $ENV{SPOCKTEST_LOG_FILE} // "${LOG_DIR}/${test_name}.log";

# Redirect all STDERR (from Perl and child processes like backticks) to the per-test log
{
    open my $stderr_log, '>>', $LOG_FILE or die "Cannot open log $LOG_FILE: $!";
    select((select($stderr_log), $| = 1)[0]);
    open STDERR, '>>&', $stderr_log or die "Cannot dup STDERR: $!";
}

sub _run_cmd_logged_wait {
    my (@cmd) = @_;
    my $pid = fork();
    if (!defined $pid) {
        die "fork() failed";
    }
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

# Data directory base
my $DATADIR_BASE = '/tmp/tmp_spock_node';

# Global state
my $nodes_created = 0;
my $node_count = 0;
my @node_ports = ();
my @node_datadirs = ();

# Add PostgreSQL bin to PATH
$ENV{PATH} = "$PG_BIN:$ENV{PATH}";

# Disable user's psqlrc to prevent interference with test output
# (e.g., "\pset pager" produces "Pager usage is off." which breaks tests)
$ENV{PSQLRC} = '/dev/null';
$ENV{PSQL_HISTORY} = '/dev/null';

sub get_test_config {
    return {
        node_count => $node_count,
        node_ports => \@node_ports,
        host => $HOST,
        db_name => $DB_NAME,
        db_user => $DB_USER,
        db_password => $DB_PASSWORD,
        pg_bin => $PG_BIN,
        node_datadirs => \@node_datadirs,
        log_dir => $LOG_DIR,
        log_file => $LOG_FILE
    };
}

# Helper function to run system commands and bail on failure
sub system_or_bail {
    my @cmd = @_;
    my $rc = _run_cmd_logged_wait(@cmd);
    if ($rc != 0) {
        die "Command failed with exit code $rc: @cmd";
    }
}

# Helper function to run system commands and bail on failure
sub psql_or_bail {
    my ($node_num, $cmd) = @_;
    my $node_port = ($BASE_PORT + $node_num - 1);
    my @psql_cmd = ("$PG_BIN/psql", '-X', '-p', $node_port, '-d', $DB_NAME, '-t', '-c', $cmd);

    my $rc = _run_cmd_logged_wait(@psql_cmd);
    if ($rc != 0) {
        die "Command failed with exit code $rc: @psql_cmd";
    }
}

# Helper function to run commands and test results
sub command_ok {
    my ($cmd, $test_name) = @_;
    my $rc = _run_cmd_logged_wait(@$cmd);
    if ($rc == 0) {
        pass($test_name);
        return 1;
    } else {
        fail("$test_name: Command failed with exit code $rc");
        return 0;
    }
}

# Helper function to run commands that might fail (like creating existing users)
sub system_maybe {
    my @cmd = @_;
    my $rc = _run_cmd_logged_wait(@cmd);
    return $rc == 0;
}

# lolor refuses CREATE EXTENSION unless its library is preloaded, so once
# ensure_lolor() succeeds every cluster created afterwards loads it.
my $preload_lolor = 0;

# Build and install the lolor extension if it is not already present.
# Returns true when lolor is available. Callers should skip_all (rather
# than fail) when this returns false, e.g. no network to clone the repo.
# Must be called before create_cluster(), which adds lolor to
# shared_preload_libraries.
sub ensure_lolor {
    my $sharedir = `$PG_BIN/pg_config --sharedir`;
    chomp $sharedir;
    return $preload_lolor = 1
        if $sharedir && -f "$sharedir/extension/lolor.control";

    my $build = "/tmp/spock_lolor_build";
    my $log   = "$LOG_DIR/lolor_build.log";
    my $repo  = 'https://github.com/pgEdge/lolor.git';

    # Build the newest released lolor, not whatever main happens to be:
    # main is a development branch and a bad commit there would break these
    # tests for reasons that have nothing to do with spock.
    #
    # lolor publishes no GitHub releases, only tags, so the release is the
    # highest vN.N.N tag.  Pre-release tags (v1.2.3-rc.1) carry a suffix and
    # are excluded by the pattern; sort -V then orders the rest by version
    # rather than lexically, so v1.2.10 would outrank v1.2.9.
    my $tag = `git ls-remote --tags --refs $repo 2>> '$log' | awk -F/ '{print \$NF}' | grep -E '^v[0-9]+(\\.[0-9]+)*\$' | sort -V | tail -1`;
    chomp $tag;

    # No tag means no network, or the tagging scheme changed.  Report failure
    # so the caller skips, rather than silently falling back to main.
    return 0 unless $tag =~ /^v[0-9][0-9.]*$/;

    system('rm', '-rf', $build);
    my $rc = system("git clone --depth 1 --branch $tag $repo $build >> '$log' 2>&1");
    return 0 if $rc != 0;
    $rc = system("make -C $build USE_PGXS=1 PG_CONFIG='$PG_BIN/pg_config' install >> '$log' 2>&1");
    return 0 if $rc != 0;
    return $preload_lolor =
        ($sharedir && -f "$sharedir/extension/lolor.control") ? 1 : 0;
}

# Return the output_plugin_libraries line a node needs, or '' if the server
# does not have that GUC (to satisfy security fix 2a29b607dbb).
#
# The GUC is absent from servers predating the fix, and an unrecognised
# parameter in postgresql.conf stops the postmaster from starting at all.
# A bindir is taken as an argument because the upgrade tests run against more
# than one installation.
#
# A probe that cannot run at all is a broken install, not an old server, and
# must not be mistaken for one: returning '' there would omit the setting and
# turn the failure into a slot creation error thirty seconds later, in another
# test file.  Die instead.  The answer is per-bindir invariant, so cache it --
# create_postgresql_conf() runs once per node.
my %output_plugin_libraries_cache;

sub output_plugin_libraries_conf {
    my ($pg_bin) = @_;
    $pg_bin = $PG_BIN unless defined $pg_bin && length $pg_bin;

    return $output_plugin_libraries_cache{$pg_bin}
        if exists $output_plugin_libraries_cache{$pg_bin};

    my $described = `"$pg_bin/postgres" --describe-config 2>/dev/null`;
    die "could not run $pg_bin/postgres --describe-config (wait status $?)\n"
        if $? != 0;

    # Core's defaults are kept alongside spock_output so nothing relying on
    # them changes behaviour.
    my $line = $described =~ /^output_plugin_libraries\b/m
        ? "output_plugin_libraries='pgoutput, test_decoding, spock_output'\n"
        : '';

    return $output_plugin_libraries_cache{$pg_bin} = $line;
}

# Create PostgreSQL configuration file
sub create_postgresql_conf {
    my ($datadir, $port) = @_;

    open(my $conf, '>>', "$datadir/postgresql.conf") or die "Cannot open config file: $!";
    print $conf "shared_buffers=1GB\n";
    print $conf "shared_preload_libraries='"
              . ($preload_lolor ? 'spock, lolor' : 'spock') . "'\n";
    print $conf output_plugin_libraries_conf($PG_BIN);
    print $conf "wal_level=logical\n";
    print $conf "spock.enable_ddl_replication=on\n";
    print $conf "spock.include_ddl_repset=on\n";
    print $conf "spock.allow_ddl_from_functions=on\n";
    print $conf "spock.exception_behaviour=sub_disable\n";
    print $conf "spock.conflict_resolution=last_update_wins\n";
    print $conf "track_commit_timestamp=on\n";
    print $conf "spock.exception_replay_queue_size='1MB'\n";
    print $conf "spock.enable_spill=on\n";
    print $conf "port=$port\n";
    print $conf "listen_addresses='*'\n";

    # Enable logging
    print $conf "logging_collector=on\n";
    print $conf "log_directory='$LOG_DIR'\n";
    print $conf "log_filename='00$port.log'\n";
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
    print $conf "log_statement_stats=on\n";

    close($conf);
}

# Create multi-node Spock cluster
sub create_cluster {
    my ($num_nodes, $test_name) = @_;
    $num_nodes //= 2;
    $test_name //= "Create $num_nodes-node Spock cluster";

    # Initialize arrays
    @node_ports = ();
    @node_datadirs = ();
    $node_count = $num_nodes;

    # Generate ports and datadirs for all nodes
    for (my $i = 0; $i < $num_nodes; $i++) {
        my $port = $BASE_PORT + $i;
        my $datadir = "${DATADIR_BASE}_${i}_datadir";
        push @node_ports, $port;
        push @node_datadirs, $datadir;
    }

    # Clean up any existing test directories
    for my $datadir (@node_datadirs) {
        system_or_bail 'rm', '-rf', $datadir;
    }

    # Initialize PostgreSQL data directories for all nodes
    for (my $i = 0; $i < $num_nodes; $i++) {
        system_or_bail "$PG_BIN/initdb", '-A', 'trust', '-D', $node_datadirs[$i];
    }

    # Ensure logs directory exists (uses TESTLOGDIR from env or relative logs/)
    system_or_bail 'mkdir', '-p', $LOG_DIR;
    system_or_bail 'chmod', '755', $LOG_DIR;

    # Copy configuration files if they exist
    if (-f 'regress-pg_hba.conf') {
        for my $datadir (@node_datadirs) {
            system_or_bail 'cp', 'regress-pg_hba.conf', "$datadir/pg_hba.conf";
        }
    }

    # Create PostgreSQL configuration for all nodes
    for (my $i = 0; $i < $num_nodes; $i++) {
        create_postgresql_conf($node_datadirs[$i], $node_ports[$i]);
    }

    # Start PostgreSQL instances for all nodes
    for (my $i = 0; $i < $num_nodes; $i++) {
        system("$PG_BIN/postgres -D $node_datadirs[$i] >> '$LOG_FILE' 2>&1 &");
    }

    # Wait for the servers to accept connections rather than guessing how long
    # they need.  The timeout is generous so that a loaded machine still gets
    # to start; the cost when startup is quick is only the polling interval.
    for (my $i = 0; $i < $num_nodes; $i++) {
        wait_for_pg_ready($HOST, $node_ports[$i], $PG_BIN, 60)
            or die "n" . ($i + 1) . " did not accept connections on port "
                   . "$node_ports[$i] within 60s";
    }

    # Create superuser on all nodes (ignore if already exists)
    for (my $i = 0; $i < $num_nodes; $i++) {
        system_maybe "$PG_BIN/psql", '-p', $node_ports[$i], '-d', 'postgres', '-c', "CREATE USER super SUPERUSER";
    }

    # Create database and user for testing on all nodes (ignore if already exists)
    for (my $i = 0; $i < $num_nodes; $i++) {
        system_maybe "$PG_BIN/psql", '-p', $node_ports[$i], '-d', 'postgres', '-c', "CREATE DATABASE $DB_NAME";
        system_maybe "$PG_BIN/psql", '-p', $node_ports[$i], '-d', $DB_NAME, '-c', "CREATE USER $DB_USER SUPERUSER";
    }

    # Install Spock extension on all nodes
    for (my $i = 0; $i < $num_nodes; $i++) {
        system_or_bail "$PG_BIN/psql", '-p', $node_ports[$i], '-d', $DB_NAME, '-c', "CREATE EXTENSION IF NOT EXISTS spock";
        system_or_bail "$PG_BIN/psql", '-p', $node_ports[$i], '-d', $DB_NAME, '-c', "ALTER EXTENSION spock UPDATE";
    }

    # Test if PostgreSQL instances are running
    for (my $i = 0; $i < $num_nodes; $i++) {
        my $node_name = "n" . ($i + 1);
        command_ok([ "$PG_BIN/pg_isready", '-h', $HOST, '-p', $node_ports[$i], '-U', $DB_USER ], "$node_name is running");
    }

    # Test Spock extension on all nodes
    for (my $i = 0; $i < $num_nodes; $i++) {
        my $node_name = "n" . ($i + 1);
        command_ok([ "$PG_BIN/psql", '-p', $node_ports[$i], '-d', $DB_NAME, '-c', "SELECT 1 FROM pg_extension WHERE extname = 'spock'" ], "Check Spock extension on $node_name");
    }

    # Create nodes
    for (my $i = 0; $i < $num_nodes; $i++) {
        my $node_name = "n" . ($i + 1);
        system_or_bail "$PG_BIN/psql", '-p', $node_ports[$i], '-d', $DB_NAME, '-c', "SELECT spock.node_create('$node_name', 'host=$HOST dbname=$DB_NAME port=$node_ports[$i] user=$DB_USER password=$DB_PASSWORD')";
    }

    $nodes_created = 1;

    pass($test_name);
    return 1;
}

# Cross-wire nodes with subscriptions following the cross-wire.json workflow
# Takes number of nodes and node names as parameters for flexibility
sub cross_wire {
    my ($num_nodes, $node_names, $test_name) = @_;
    $test_name //= 'Cross-wire nodes with subscriptions';

    die "No cluster created. Call create_cluster() first." unless $nodes_created;
    die "Number of nodes cannot exceed cluster size" unless $num_nodes <= $node_count;
    die "Node names array must match number of nodes" unless @$node_names == $num_nodes;

    # Step 1: Create subscriptions between all nodes (full mesh, skip self)
    for (my $i = 0; $i < $num_nodes; $i++) {
        for (my $j = 0; $j < $num_nodes; $j++) {
            next if $i == $j; # Skip self-subscription

            my $source_node = $node_names->[$i];
            my $target_node = $node_names->[$j];
            my $sub_name = "sub_${source_node}_${target_node}";

            # Create subscription from source_node to target_node
            system_or_bail(
                "$PG_BIN/psql",
                '-p', $node_ports[$i],
                '-d', $DB_NAME,
                '-c', "SELECT spock.sub_create('$sub_name', 'host=$HOST dbname=$DB_NAME port=$node_ports[$j] user=$DB_USER password=$DB_PASSWORD', ARRAY['default', 'default_insert_only', 'ddl_sql'], true, true)"
            );
        }
    }

    # Step 2: Create replication sets for each node
    for (my $i = 0; $i < $num_nodes; $i++) {
        my $node_name = $node_names->[$i];
        my $repset_name = "${node_name}r" . ($i + 1);

        system_or_bail(
            "$PG_BIN/psql",
            '-p', $node_ports[$i],
            '-d', $DB_NAME,
            '-c', "SELECT spock.repset_create('$repset_name', true, true, true, true)"
        );
    }

    # Step 3: Wait for every subscription to finish its initial sync
    for (my $i = 0; $i < $num_nodes; $i++) {
        for (my $j = 0; $j < $num_nodes; $j++) {
            next if $i == $j;
            wait_for_cross_wired_sub($i + 1,
                "sub_$node_names->[$i]_$node_names->[$j]");
        }
    }

    pass($test_name);
    return 1;
}

# The subscriptions of a cross-wired pair sync from each other at the same
# time.  A fixed sleep can end before the syncs do, and a test that then runs
# DDL races the structure sync.  Wait until the subscription replicates
# instead.
sub wait_for_cross_wired_sub {
    my ($node_num, $sub_name) = @_;
    BAIL_OUT("subscription $sub_name on n$node_num is not replicating after 180s")
        unless wait_for_sub_status($node_num, $sub_name, 'replicating', 180);
}

# Cross-wire only the first 2 nodes (n1 and n2)
sub cross_wire_first_two {
    my ($test_name) = @_;
    $test_name //= 'Cross-wire first 2 nodes (n1 and n2)';

    die "No cluster created. Call create_cluster() first." unless $nodes_created;
    die "Need at least 2 nodes to cross-wire first two" unless $node_count >= 2;

    # Create subscriptions only between the first 2 nodes (n1 and n2)
    for (my $i = 0; $i < 2; $i++) {
        for (my $j = 0; $j < 2; $j++) {
            next if $i == $j; # Skip self-subscription

            my $source_node = "n" . ($i + 1);
            my $target_node = "n" . ($j + 1);
            my $sub_name = "sub_${source_node}_${target_node}";

            system_or_bail "$PG_BIN/psql", '-p', $node_ports[$i], '-d', $DB_NAME, '-c', "SELECT spock.sub_create('$sub_name', 'host=$HOST dbname=$DB_NAME port=$node_ports[$j] user=$DB_USER password=$DB_PASSWORD', ARRAY['default', 'default_insert_only', 'ddl_sql'], true, true)";
        }
    }

    # Wait for every subscription to finish its initial sync
    wait_for_cross_wired_sub(1, 'sub_n1_n2');
    wait_for_cross_wired_sub(2, 'sub_n2_n1');

    pass($test_name);
    return 1;
}

# Destroy multi-node Spock cluster
sub destroy_cluster {
    my ($test_name) = @_;
    $test_name //= 'Destroy multi-node Spock cluster';

    if ($nodes_created) {
        # Cleanup subscriptions and nodes (ignore errors for subscriptions that don't exist)
        for (my $i = 0; $i < $node_count; $i++) {
			# Remove each subscription, created on the node
            system_maybe "$PG_BIN/psql", '-p', $node_ports[$i], '-d', $DB_NAME, '-c',
			  "SELECT sub_name AS deleted_subscriptions,sub_origin,sub_target
			  FROM spock.subscription s, LATERAL spock.sub_drop(s.sub_name)";
        }

        # Best-effort logical cleanup. A failed node_drop (e.g. a node that
        # was never fully set up) must NOT abort teardown: the servers below
        # share fixed ports/datadirs with every other test, so a leaked
        # postmaster poisons the next test in the run.
        for (my $i = 0; $i < $node_count; $i++) {
            my $node_name = "n" . ($i + 1);
            system_maybe "$PG_BIN/psql", '-p', $node_ports[$i], '-d', $DB_NAME, '-c', "SELECT spock.node_drop('$node_name')";
        }

        # Stop PostgreSQL instances (must always run).  Run pg_ctl stop
        # synchronously (no trailing '&') so its built-in wait blocks until
        # the postmaster has actually exited before we rm -rf the datadir --
        # otherwise rm could race a still-live postmaster and leak a process
        # holding the fixed port/datadir into the next test.  Use plain
        # system() (not system_or_bail) so a failed stop still does not abort
        # teardown.
        for (my $i = 0; $i < $node_count; $i++) {
            system("$PG_BIN/pg_ctl stop -D $node_datadirs[$i] -m immediate >> '$LOG_FILE' 2>&1");
        }

        # Brief margin for the OS to release ports/sockets after exit.
        sleep(2);

        # Clean up test directories (must always run).
        for my $datadir (@node_datadirs) {
            system('rm', '-rf', $datadir);
        }

        $nodes_created = 0;
        $node_count = 0;
        @node_ports = ();
        @node_datadirs = ();
    }

    pass($test_name);
    return 1;
}

sub run_on_node {
    my ($node_num, $cmd) = @_;
    my $node_port = ($BASE_PORT + $node_num - 1);
    my $result = `$PG_BIN/psql -X -p $node_port -d $DB_NAME -t -c "$cmd"`;
    chomp($result);
    return $result;
}

sub scalar_query {
    my ($node_num, $cmd) = @_;
    my $result = run_on_node($node_num, $cmd);
    $result =~ s/\s+//g;
    return $result;
}

# Poll subscription status until it matches $expected or timeout expires.
sub wait_for_sub_status {
    my ($node_num, $sub_name, $expected, $timeout) = @_;
    $timeout //= 30;
    for (1 .. $timeout) {
        my $st = scalar_query($node_num,
            "SELECT status FROM spock.sub_show_status() " .
            "WHERE subscription_name = '$sub_name'");
        return 1 if defined $st && $st eq $expected;
        sleep(1);
    }
    return 0;
}

# Poll exception_log until at least one row matches $where or timeout expires.
sub wait_for_exception_log {
    my ($node_num, $where, $timeout) = @_;
    $timeout //= 30;
    for (1 .. $timeout) {
        my $cnt = scalar_query($node_num,
            "SELECT count(*) FROM spock.exception_log WHERE $where");
        return 1 if defined $cnt && $cnt >= 1;
        sleep(1);
    }
    return 0;
}

# Poll pg_isready until the server accepts connections or timeout expires.
sub wait_for_pg_ready {
    my ($host, $port, $pg_bin, $timeout) = @_;
    $pg_bin //= $PG_BIN;
    $timeout //= 30;
    for (1 .. $timeout * $POLL_PER_SECOND) {
        my $rc = system("$pg_bin/pg_isready -h $host -p $port -q 2>/dev/null");
        return 1 if $rc == 0;
        usleep($POLL_INTERVAL_US);
    }
    return 0;
}

# Path to a node's server log.  create_postgresql_conf() names it after the
# port, so this has to agree with the log_filename set there.
sub node_logfile {
    my ($node_num) = @_;
    my $port = ($BASE_PORT + $node_num - 1);
    return "$LOG_DIR/00$port.log";
}

# Current end of a node's log.  Take this before the action under test, then
# pass it to log_since() or wait_for_log() to ignore everything written
# earlier -- otherwise a match from a previous phase counts as a hit.
sub log_offset {
    my ($node_num) = @_;
    return (-s node_logfile($node_num)) // 0;
}

# A node's log from $offset onward.
#
# Dies rather than returning nothing when the log cannot be read.  Callers
# search the result for a pattern, and an unreadable log looks exactly like a
# readable one that does not contain it -- so returning '' turns a broken read
# into a passing unlike().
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

# Poll a node's log for $pattern, ignoring anything before $offset.  Returns
# true on match, false on timeout.
sub wait_for_log {
    my ($node_num, $pattern, $offset, $timeout) = @_;
    $timeout //= 30;
    for (1 .. $timeout * $POLL_PER_SECOND) {
        return 1 if log_since($node_num, $offset) =~ $pattern;
        usleep($POLL_INTERVAL_US);
    }
    return 0;
}

# Poll $query on $node_num until it returns $expected.  Returns true on match,
# false on timeout.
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

# Wait until $to_node has applied everything $from_node has written so far.
# A non-transactional sync_event is decoded outside any remote transaction and
# ordered after the preceding commit, so the origin reaching its LSN means the
# apply worker finished handle_commit() -- replay queue reset, use_try_block
# cleared -- and is back in its wait loop.  A plain SELECT then sees whatever
# $from_node sent.  Returns true on success, false on timeout.
#
# $origin_name defaults to the name create_cluster() gives the node.
sub sync_nodes {
    my ($from_node, $to_node, $origin_name, $timeout) = @_;
    $origin_name //= "n$from_node";
    $timeout     //= 30;

    my $lsn = scalar_query($from_node, "SELECT spock.sync_event()");
    return 0 unless defined $lsn && $lsn =~ m{^[0-9A-F]+/[0-9A-F]+$}i;

    my $got = scalar_query($to_node,
        "CALL spock.wait_for_sync_event(NULL, '$origin_name', " .
        "'$lsn'::pg_lsn, $timeout)");
    return (defined $got && $got eq 't') ? 1 : 0;
}

# PID of an apply worker on $node_num, or '' if none appears before timeout.
# spock copies the bgworker name into application_name, so a worker shows up
# as "spock apply <dboid>:<subid>" (spock_worker.c).
#
# Name the subscription whenever a node runs more than one.  pg_stat_activity
# covers every database on the instance, so an unqualified match can return
# several rows, and scalar_query() strips the newline between them -- two pids
# come back as a single run of digits that still looks like a valid pid.  This
# restricts the match to the current database, resolves $sub_name to the subid
# in the worker's name when given, and dies on an ambiguous match rather than
# handing back a pid that belongs to no process.
sub apply_worker_pid {
    my ($node_num, $sub_name, $timeout) = @_;
    $timeout //= 30;

    my $match = "application_name LIKE 'spock apply %'";
    $match .= " AND application_name LIKE '%:' || (SELECT sub_id FROM " .
              "spock.subscription WHERE sub_name = '$sub_name')::text"
        if defined $sub_name;

    # string_agg keeps the result to one row, so a second worker arrives as a
    # comma rather than as more digits.
    my $query = "SELECT string_agg(pid::text, ',' ORDER BY pid) " .
                "FROM pg_stat_activity " .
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

# Background children (process-group leaders) and extra postmasters a test
# started itself, so the END block can stop them when the test leaves early
# (BAIL_OUT, die).  Without it a surviving child or node keeps its port and
# makes the next test in the run fail.
my $OWNER_PID = $$;
my @tracked_children;
my @tracked_datadirs;

sub track_child   { push @tracked_children, @_; return; }
sub track_datadir { push @tracked_datadirs, @_; return; }

sub _stop_tracked {
    return unless $$ == $OWNER_PID;

    # kill(0, ...) is true only while the group still has members, so a child
    # the test already reaped is left alone.
    for my $pid (@tracked_children) {
        next unless kill(0, -$pid);
        kill('TERM', -$pid);
    }
    for (1 .. 20) {
        last unless grep { kill(0, -$_) } @tracked_children;
        usleep(250_000);
    }
    for my $pid (@tracked_children) {
        next unless kill(0, -$pid);
        kill('KILL', -$pid);
        waitpid($pid, 0);
    }
    for my $dir (@tracked_datadirs) {
        next unless -f "$dir/postmaster.pid";
        system("$PG_BIN/pg_ctl -D '$dir' -m immediate -w stop >/dev/null 2>&1");
    }
}

# Take a node whose join completed out of the cluster, the way a person has
# to: spock_create_subscriber --cleanup refuses a live cluster member.  Drops
# the reverse subscriptions on the other nodes (their slots live on the node,
# so it must still be running), then the node's own subscriptions, then stops
# it and removes its data directory and the pending-cleanup record.  Nodes
# are given by port.  Returns true if every drop worked and the directory is
# gone.
sub teardown_joined_node {
    my ($node_port, $node_name, $datadir, @peer_ports) = @_;

    my $failed = 0;
    my $on_port = sub {
        my ($port, $sql) = @_;
        system("$PG_BIN/psql", '-X', '-q', '-v', 'ON_ERROR_STOP=1',
               '-p', $port, '-d', $DB_NAME, '-c', $sql) == 0
          or do { $failed++;
                  diag("teardown of $node_name: failed on port $port: $sql"); };
    };

    for my $peer (@peer_ports) {
        $on_port->($peer,
            "SELECT spock.sub_drop(s.sub_name, true) FROM spock.subscription s "
          . "JOIN spock.node n ON n.node_id = s.sub_origin "
          . "WHERE n.node_name = '$node_name'");
    }
    $on_port->($node_port,
        "SELECT spock.sub_drop(sub_name, true) FROM spock.subscription");
    system("$PG_BIN/pg_ctl -D '$datadir' -m fast -w stop >/dev/null 2>&1")
        if -f "$datadir/postmaster.pid";
    remove_tree($datadir) if -d $datadir;
    unlink("$datadir.spock_bidir_pending.json");
    return !$failed && !-d $datadir;
}

# Ensure cleanup on module destruction
END {
    _stop_tracked();
    destroy_cluster() if $nodes_created;
}

1;
