# =============================================================================
# Test: 085_create_subscriber_rmgr_replay.pl
#
# The clone is started without spock until the source's spock catalog is
# stripped, but the WAL it replays up to the restore point can contain records
# of spock's own resource manager (resource.dat dumps, written at a table
# sync, at ADD_NODE and when the provider shuts down).  Redo of such a record
# with the resource manager unregistered stops with "resource manager with ID
# ... not registered", and every retry on that backup stops at the same
# record.
#
# SPOCK_CREATE_SUBSCRIBER_TEST_PAUSE_BEFORE=restore_point freezes the utility
# after the base backup; restarting the provider then writes the shutdown
# dump into the window between the backup and the restore point.  After the
# resume the join must succeed and the clone must have replayed the record.
# =============================================================================

use strict;
use warnings;
use Test::More;
use File::Path qw(remove_tree);
use POSIX qw(WNOHANG);
use lib '.';
use SpockTest qw(create_cluster cross_wire destroy_cluster system_or_bail
                 get_test_config scalar_query wait_for_pg_ready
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

create_cluster(2, 'Create provider cluster');
cross_wire(2, ['n1', 'n2'], 'Cross-wire n1 <-> n2 so the provider has progress entries to dump');

my $config      = get_test_config();
my $host        = $config->{host};
my $dbname      = $config->{db_name};
my $db_user     = $config->{db_user};
my $db_password = $config->{db_password};
my $pg_bin      = $config->{pg_bin};
my $log_dir     = $config->{log_dir};
my $n1_port     = $config->{node_ports}->[0];
my $n1_datadir  = $config->{node_datadirs}->[0];

my $n1_dsn = "host=$host port=$n1_port dbname=$dbname"
           . " user=$db_user password=$db_password";

my $n3_port    = $n1_port + 2;
my $n3_datadir = '/tmp/tmp_spock_node_1_datadir_085_rmgr_replay';
track_datadir($n3_datadir);
my $n3_dsn     = "host=$host port=$n3_port dbname=$dbname"
               . " user=$db_user password=$db_password";
remove_tree($n3_datadir) if -d $n3_datadir;

my $n3_conf = '/tmp/tmp_spock_node_1_postgresql.conf.override_085';
my $n3_log  = "$log_dir/00${n3_port}.log";
unlink($n3_log);
open my $conf_fh, '>', $n3_conf or die "Cannot write $n3_conf: $!";
print $conf_fh "shared_preload_libraries='spock'\n";
print $conf_fh output_plugin_libraries_conf($pg_bin);
print $conf_fh "wal_level=logical\n";
print $conf_fh "track_commit_timestamp=on\n";
print $conf_fh "port=$n3_port\n";
print $conf_fh "listen_addresses='*'\n";
print $conf_fh "logging_collector=on\n";
print $conf_fh "log_directory='$log_dir'\n";
print $conf_fh "log_filename='00${n3_port}.log'\n";
close $conf_fh;

system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
    'CREATE TABLE t085 (id int PRIMARY KEY, v text)';
system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
    "INSERT INTO t085 SELECT g, 'pre' FROM generate_series(1, 100) g";

sub terminate_child {
    my ($pid) = @_;

    # kill(sig, 0) signals this process's own group, which must never happen
    return unless defined $pid && $pid > 0;
    kill('TERM', -$pid);
    for (1 .. 30) {
        return if waitpid($pid, WNOHANG) == $pid;
        sleep(1);
    }
    diag("child $pid ignored SIGTERM for 30s; sending KILL to its process group");
    kill('KILL', -$pid);
    waitpid($pid, 0);
}

my $paused = "${n3_datadir}.spock_bidir_test_paused";
my $resume = "${n3_datadir}.spock_bidir_test_resume";
my $scs_log = "$log_dir/scs_rmgr_replay.log";
unlink($scs_log, $paused, $resume);

my $pid = fork();
die "fork() failed: $!" unless defined $pid;
if ($pid == 0) {
    open(my $fh, '>>', $scs_log) or die $!;
    open(STDOUT, '>&', $fh) or die $!;
    open(STDERR, '>&', $fh) or die $!;
    $ENV{SPOCK_CREATE_SUBSCRIBER_TEST_PAUSE_BEFORE} = 'restore_point';
    setpgrp(0, 0);    # own group, so END can stop it if a check dies
    exec($SCS_BIN,
         '--pgdata',          $n3_datadir,
         '--subscriber-name', 'n3',
         '--provider-dsn',    $n1_dsn,
         '--subscriber-dsn',  $n3_dsn,
         '--postgresql-conf', $n3_conf) or POSIX::_exit(127);
}
track_child($pid);

my $reached = 0;
for (1 .. 120) {
    if (-e $paused) { $reached = 1; last; }
    last if waitpid($pid, WNOHANG) == $pid;
    sleep(1);
}
ok($reached, 'utility reached the pause after the base backup')
    or do { diag(`tail -30 $scs_log`); terminate_child($pid); done_testing(); exit 1; };

# The shutdown of the provider writes one resource.dat dump record per
# progress entry; they land after the backup started and before the restore
# point the utility creates once it is resumed.
is(system("$pg_bin/pg_ctl -D '$n1_datadir' -m fast -w restart >/dev/null 2>&1"), 0,
   'the provider was restarted while the utility was paused');
ok(wait_for_pg_ready($host, $n1_port, $pg_bin, 60), 'the provider accepts connections again');
system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
    "INSERT INTO t085 SELECT g, 'during' FROM generate_series(101, 150) g";

open(my $rf, '>', $resume) or die $!;
close($rf);

my $rc;
for (1 .. 300) {
    if (waitpid($pid, WNOHANG) == $pid) { $rc = ($? & 127) ? 128 + ($? & 127) : ($? >> 8); last; }
    sleep(1);
}
terminate_child($pid) unless defined $rc;
is($rc, 0, 'the join succeeds although the replayed WAL holds spock resource-manager records')
    or diag(`tail -40 $scs_log`);

open my $lf, '<', $n3_log or die "cannot read $n3_log: $!";
my $n3_text = do { local $/; <$lf> };
close $lf;
unlike($n3_text, qr/resource manager with ID \d+ not registered/,
       'redo did not stop at an unregistered resource manager');
like($n3_text, qr/SPOCK rmgr: resource\.dat dump replayed \(event=shutdown/,
     'the clone replayed the provider\'s shutdown dump with the resource manager registered');

is(scalar(`$pg_bin/psql -X -p $n3_port -d $dbname -t -A -c "SELECT pg_is_in_recovery()"`),
   "f\n", 'the new node is promoted');
is(scalar(`$pg_bin/psql -X -p $n3_port -d $dbname -t -A -c "SELECT count(*) FROM spock.subscription"`),
   "1\n", 'the new node has its subscription');
my $rows = 0;
for (1 .. 60) {
    $rows = `$pg_bin/psql -X -p $n3_port -d $dbname -t -A -c "SELECT count(*) FROM t085"`;
    chomp $rows;
    last if $rows eq '150';
    sleep(1);
}
is($rows, '150', 'the rows from before and during the pause are on the new node');

ok(teardown_joined_node($n3_port, 'n3', $n3_datadir),
   'the new node is torn down');
unlink($paused, $resume);

destroy_cluster('Destroy test cluster');
done_testing();
