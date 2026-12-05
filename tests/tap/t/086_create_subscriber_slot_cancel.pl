#!/usr/bin/perl
# =============================================================================
# Test: 086_create_subscriber_slot_cancel.pl - the source slot creation of a
#       --bidirectional join must be stoppable
# =============================================================================
# pg_create_logical_replication_slot() waits for every write transaction that
# was running when it started.  With one held open on the source, the utility
# must still stop (a) on SIGTERM, (b) at --max-wait, and (c) a killed utility
# must not leave a slot behind once the transaction ends -- the source backend
# notices the lost client (client_connection_check_interval) and gives up.
#
#   (a) SIGTERM during the slot creation -> exit 1 within seconds, "Canceling",
#       no slot
#   (b) --max-wait 8 -> exit 1 after about 8 seconds with the timeout message,
#       no slot
#   (c) SIGKILL of the utility -> the waiting backend on the source goes away
#       within seconds; no slot once the writer ends
# =============================================================================

use strict;
use warnings;
use Test::More;
use File::Path qw(remove_tree);
use POSIX qw(WNOHANG);
use Time::HiRes qw(time);
use lib '.';
use SpockTest qw(create_cluster cross_wire destroy_cluster system_or_bail
                 get_test_config scalar_query output_plugin_libraries_conf
                 track_child track_datadir);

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
cross_wire(2, ['n1', 'n2'], 'Cross-wire n1 <-> n2 bidirectionally');

my $n1_port = $node_ports->[0];
my $n1_dsn = "host=$host port=$n1_port dbname=$dbname"
           . " user=$db_user password=$db_password";
my $n3_port    = $node_ports->[1] + 1;
my $n3_datadir = '/tmp/tmp_spock_node_2_datadir_bidir_slotcancel';
track_datadir($n3_datadir);
my $n3_pending = "${n3_datadir}.spock_bidir_pending.json";
my $n3_dsn     = "host=$host port=$n3_port dbname=$dbname"
               . " user=$db_user password=$db_password";

my $n3_conf = '/tmp/tmp_spock_node_2_postgresql.conf.override.slotcancel';
open my $conf_fh, '>', $n3_conf or die "Cannot write $n3_conf: $!";
print $conf_fh "shared_preload_libraries='spock'\n";
print $conf_fh output_plugin_libraries_conf($pg_bin);
print $conf_fh "wal_level=logical\n";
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

system_or_bail "$pg_bin/psql", '-X', '-q', '-p', $n1_port, '-d', $dbname, '-c',
    "CREATE TABLE slotcancel_t (a int)";

sub terminate_child {
    my ($pid) = @_;
    return unless defined $pid && $pid > 0;
    kill('TERM', -$pid);
    for (1 .. 30) { return if waitpid($pid, WNOHANG) == $pid; sleep(1); }
    kill('KILL', -$pid);
    waitpid($pid, 0);
}

sub n3_slots {
    return scalar_query(1,
        "SELECT count(*) FROM pg_replication_slots WHERE slot_name LIKE 'spk_%n3%'");
}

sub creating_backends {
    return scalar_query(1, "SELECT count(*) FROM pg_stat_activity"
        . " WHERE query LIKE '%pg_create_logical_replication_slot%'"
        . " AND pid <> pg_backend_pid()");
}

sub start_join {
    my ($log, @extra) = @_;
    remove_tree($n3_datadir) if -d $n3_datadir;
    unlink($n3_pending) if -f $n3_pending;
    unlink($log);
    my $pid = fork();
    die "fork() failed: $!" unless defined $pid;
    if ($pid == 0) {
        open(my $fh, '>>', $log) or die $!;
        open(STDOUT, '>&', $fh) or die $!;
        open(STDERR, '>&', $fh) or die $!;
        setpgrp(0, 0);
        exec($SCS_BIN, '--bidirectional',
             '--pgdata',          $n3_datadir,
             '--subscriber-name', 'n3',
             '--provider-dsn',    $n1_dsn,
             '--subscriber-dsn',  $n3_dsn,
             '--postgresql-conf', $n3_conf,
             @extra) or POSIX::_exit(127);
    }
    track_child($pid);
    return $pid;
}

sub wait_creating {
    my ($pid) = @_;
    my $n = 0;
    for (1 .. 60) {
        $n = creating_backends();
        last if $n ne '0';
        last if waitpid($pid, WNOHANG) == $pid;
        sleep(1);
    }
    return $n;
}

sub wait_exit {
    my ($pid, $secs) = @_;
    for (1 .. $secs) {
        return ($? >> 8) if waitpid($pid, WNOHANG) == $pid;
        sleep(1);
    }
    return undef;
}

sub slurp {
    my ($f) = @_;
    open my $fh, '<', $f or return '';
    local $/;
    my $t = <$fh>;
    close $fh;
    return $t // '';
}

# A write transaction held open on the source for the whole test.
my $wpid = fork();
die "fork() failed: $!" unless defined $wpid;
if ($wpid == 0) {
    open(STDOUT, '>', '/dev/null') or die $!;
    open(STDERR, '>', '/dev/null') or die $!;
    setpgrp(0, 0);
    exec("$pg_bin/psql", '-X', '-q', '-p', $n1_port, '-d', $dbname, '-c',
         "BEGIN; INSERT INTO slotcancel_t VALUES (1); SELECT pg_sleep(600);")
        or POSIX::_exit(127);
}
track_child($wpid);
my $holding = 0;
for (1 .. 30) {
    $holding = scalar_query(1, "SELECT count(*) FROM pg_stat_activity"
        . " WHERE query LIKE '%slotcancel_t%' AND state = 'active'"
        . " AND pid <> pg_backend_pid()");
    last if $holding ne '0';
    sleep(1);
}
isnt($holding, '0', 'a write transaction is open on the source')
    or BAIL_OUT('could not hold a transaction open');

# (a) SIGTERM
{
    my $log = "$log_dir/scs_slotcancel_term.log";
    my $pid = start_join($log);
    isnt(wait_creating($pid), '0', '(a) the utility waits in the slot creation')
        or do { diag(slurp($log)); terminate_child($pid); terminate_child($wpid); done_testing(); exit 1 };
    sleep(2);
    my $t0 = time();
    kill('TERM', $pid);
    my $rc = wait_exit($pid, 30);
    my $took = time() - $t0;
    terminate_child($pid) unless defined $rc;
    is($rc, 1, '(a) SIGTERM makes the utility exit with status 1');
    cmp_ok($took, '<', 20, sprintf('(a) it stopped within %.1fs', $took));
    like(slurp($log), qr/Canceling\.\.\./, '(a) the cancellation is reported');
    is(n3_slots(), '0', '(a) no slot is left on the source');
    is(creating_backends(), '0', '(a) the slot creation was cancelled on the source');
}

# (b) --max-wait
{
    my $log = "$log_dir/scs_slotcancel_maxwait.log";
    my $pid = start_join($log, '--max-wait', '8');
    isnt(wait_creating($pid), '0', '(b) the utility waits in the slot creation')
        or do { diag(slurp($log)); terminate_child($pid); terminate_child($wpid); done_testing(); exit 1 };
    my $t0 = time();
    my $rc = wait_exit($pid, 60);
    my $took = time() - $t0;
    terminate_child($pid) unless defined $rc;
    is($rc, 1, '(b) --max-wait makes the utility exit with status 1');
    cmp_ok($took, '<', 30, sprintf('(b) it stopped after %.1fs', $took));
    like(slurp($log), qr/timed out after 8 second\(s\) waiting to create replication slot/,
         '(b) the timeout is reported');
    is(n3_slots(), '0', '(b) no slot is left on the source');
    is(creating_backends(), '0', '(b) the slot creation was cancelled on the source');
}

# (c) SIGKILL.  Needs client_connection_check_interval, which not every
# platform has; skip loudly where the server rejects it.
my $check_supported = system("$pg_bin/psql", '-X', '-q', '-p', $n1_port,
    '-d', $dbname, '-c', "SET client_connection_check_interval = '1s'") == 0;
SKIP: {
    skip('client_connection_check_interval is not available on this platform', 2)
        unless $check_supported;

    my $log = "$log_dir/scs_slotcancel_kill.log";
    my $pid = start_join($log);
    isnt(wait_creating($pid), '0', '(c) the utility waits in the slot creation')
        or do { diag(slurp($log)); terminate_child($pid); terminate_child($wpid); done_testing(); exit 1 };
    sleep(1);
    kill('KILL', $pid);
    waitpid($pid, 0);
    my $gone = 0;
    my $t0 = time();
    for (1 .. 30) {
        if (creating_backends() eq '0') { $gone = 1; last }
        sleep(1);
    }
    my $took = time() - $t0;
    ok($gone, sprintf('(c) the source backend gave up %.1fs after the utility was killed', $took));
}

# Release the writer; only now could a surviving backend finish its slot.
system_or_bail "$pg_bin/psql", '-X', '-q', '-p', $n1_port, '-d', $dbname, '-c',
    "SELECT pg_terminate_backend(pid) FROM pg_stat_activity"
    . " WHERE query LIKE '%slotcancel_t%' AND pid <> pg_backend_pid()";
terminate_child($wpid);
sleep(3);
is(n3_slots(), '0', '(c) no slot appeared on the source once the transaction ended');

remove_tree($n3_datadir) if -d $n3_datadir;
unlink($n3_pending) if -f $n3_pending;
unlink($n3_conf) if -f $n3_conf;
destroy_cluster('Destroy 2-node cluster');

done_testing();
