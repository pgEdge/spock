# =============================================================================
# Test: 083_create_subscriber_enable_order.pl
#
# spock_create_subscriber must not let a sync worker touch the provider slot
# or the replication origin between sub_create() and the point where the
# origin is positioned at the base backup's restore point.  Creating the
# subscription enabled leaves it in sync status INIT, and the INIT path drops
# and recreates the slot and advances the origin on its own.
#
# SPOCK_CREATE_SUBSCRIBER_TEST_PAUSE_BEFORE=subscribe_enable freezes the
# utility after the subscription is created and its origin positioned, and
# before it is enabled.  While frozen, the subscription must be disabled with
# local sync status READY and its origin must exist.  After the resume it must
# replicate.
#
# Also covers the plain (non-bidirectional) path's failure handling: a failed
# base backup must not leave its provider slot behind, and DROP EXTENSION must
# not run while a non-spock object depends on spock.  The restore point name
# must carry a per-run suffix.
# =============================================================================

use strict;
use warnings;
use Test::More;
use File::Path qw(remove_tree);
use POSIX qw(WNOHANG);
use lib '.';
use SpockTest qw(create_cluster destroy_cluster system_or_bail
                 get_test_config scalar_query wait_for_pg_ready
                 output_plugin_libraries_conf node_logfile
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

create_cluster(1, 'Create provider cluster');

my $config      = get_test_config();
my $host        = $config->{host};
my $dbname      = $config->{db_name};
my $db_user     = $config->{db_user};
my $db_password = $config->{db_password};
my $pg_bin      = $config->{pg_bin};
my $log_dir     = $config->{log_dir};
my $n1_port     = $config->{node_ports}->[0];

my $n1_dsn = "host=$host port=$n1_port dbname=$dbname"
           . " user=$db_user password=$db_password";

my $n2_port    = $n1_port + 1;
my $n2_datadir = '/tmp/tmp_spock_node_1_datadir_083_enable_order';
track_datadir($n2_datadir);
my $n2_dsn     = "host=$host port=$n2_port dbname=$dbname"
               . " user=$db_user password=$db_password";
remove_tree($n2_datadir) if -d $n2_datadir;

my $n2_conf = '/tmp/tmp_spock_node_1_postgresql.conf.override_083';
open my $conf_fh, '>', $n2_conf or die "Cannot write $n2_conf: $!";
print $conf_fh "shared_preload_libraries='spock'\n";
print $conf_fh output_plugin_libraries_conf($pg_bin);
print $conf_fh "wal_level=logical\n";
print $conf_fh "track_commit_timestamp=on\n";
print $conf_fh "port=$n2_port\n";
print $conf_fh "listen_addresses='*'\n";
print $conf_fh "logging_collector=on\n";
print $conf_fh "log_directory='$log_dir'\n";
print $conf_fh "log_filename='00${n2_port}.log'\n";
close $conf_fh;

system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
    'CREATE TABLE t083 (id int PRIMARY KEY, v text)';
system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
    "INSERT INTO t083 SELECT g, 'pre' FROM generate_series(1, 100) g";

sub n2_query {
    my ($sql) = @_;
    my $out = `$pg_bin/psql -X -p $n2_port -d $dbname -t -A -c "$sql" 2>&1`;
    chomp $out;
    return $out;
}

sub run_scs {
    my (@extra) = @_;
    my $out = `"$SCS_BIN" --pgdata "$n2_datadir" --subscriber-name n2 --provider-dsn "$n1_dsn" --subscriber-dsn "$n2_dsn" --postgresql-conf "$n2_conf" @extra 2>&1`;
    return ($? >> 8, $out);
}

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

sub provider_slots {
    return scalar_query(1, "SELECT count(*) FROM pg_replication_slots"
                         . " WHERE slot_type = 'logical' AND plugin = 'spock_output'");
}

# A failed base backup must not leave its slot pinning WAL on the provider.
{
    my ($rc, $out) = run_scs("--extra-basebackup-args '--waldir=/nonexistent_083_waldir'");
    isnt($rc, 0, 'a failed base backup makes the utility fail');
    is(provider_slots(), '0', 'the failed run left no slot on the provider');
    remove_tree($n2_datadir) if -d $n2_datadir;
}

# A configuration that cannot host spock must stop the run, with the slot dropped.
for my $case (
    [ 'wal_level=replica',                  qr/wal_level is "replica" .* must be "logical"/ ],
    [ "shared_preload_libraries=''",        qr/shared_preload_libraries .* does not include "spock"/ ],
) {
    my ($setting, $re) = @$case;
    my $auto = '/tmp/tmp_spock_node_1_auto.conf.override_083';
    open my $af, '>', $auto or die $!;
    print $af "$setting\n";
    close $af;
    my ($rc, $out) = run_scs("--postgresql-auto-conf '$auto'");
    isnt($rc, 0, "$setting makes the utility fail");
    like($out, $re, "the rejection names the setting for $setting");
    is(provider_slots(), '0', "the run left no slot on the provider for $setting");
    remove_tree($n2_datadir) if -d $n2_datadir;
    unlink($auto);
}

# A copy already past the source's timeline is refused; --cleanup does not
# apply to the plain path, so the hint must say to remove the directory.
{
    local $ENV{PGPASSWORD} = $db_password;
    is(system("$pg_bin/pg_basebackup -D '$n2_datadir' -d '$n1_dsn' -X stream "
              . "-c fast > /dev/null 2>&1"), 0, 'base backup of the provider taken');
    is(system("$pg_bin/pg_resetwal -f -l 000000020000000100000000 '$n2_datadir' "
              . "> /dev/null 2>&1"), 0, 'timeline of the copy advanced');
    my ($rc, $out) = run_scs();
    isnt($rc, 0, 'a copy on a later timeline makes the utility fail');
    like($out, qr/already on timeline 2, past the source's current timeline 1.*remove the data directory and retry/s,
         'the hint is to remove the data directory');
    is(provider_slots(), '0', 'the failed run left no slot on the provider');
    remove_tree($n2_datadir) if -d $n2_datadir;
}

# A directory with a live postmaster is refused before anything is written, and
# the server is left running: it is a standby of the provider, not ours to stop.
{
    local $ENV{PGPASSWORD} = $db_password;
    is(system("$pg_bin/pg_basebackup -D '$n2_datadir' -d '$n1_dsn' -X stream "
              . "-R -c fast > /dev/null 2>&1"), 0,
       'base backup of the provider taken for the standby');
    is(system("$pg_bin/pg_ctl -D '$n2_datadir' -w "
              . "-o \"-p $n2_port -c shared_preload_libraries= "
              . "-c logging_collector=off\" -l /dev/null start > /dev/null 2>&1"),
       0, 'the copy runs as a standby');
    my $before = `md5 -q '$n2_datadir/postgresql.auto.conf' 2>/dev/null`
              || `md5sum '$n2_datadir/postgresql.auto.conf'`;
    for my $mode ('') {
        my $label = 'plain path';
        my ($rc, $out) = run_scs($mode);
        isnt($rc, 0, "a running standby makes the utility fail ($label)");
        like($out, qr/a postmaster \(pid \d+\) is running from data directory/,
             "the refusal names the running postmaster ($label)");
        is(system("$pg_bin/pg_ctl -D '$n2_datadir' status > /dev/null 2>&1"), 0,
           "the standby is still running ($label)");
        my $after = `md5 -q '$n2_datadir/postgresql.auto.conf' 2>/dev/null`
                 || `md5sum '$n2_datadir/postgresql.auto.conf'`;
        is($after, $before, "the standby's configuration is untouched ($label)");
        ok(!-e "$n2_datadir/spock_bidirectional_manifest.json",
           "no manifest written into the standby's directory ($label)");
        is(provider_slots(), '0', "the refused run left no slot on the provider ($label)");
    }
    system("$pg_bin/pg_ctl -D '$n2_datadir' -m fast -w stop >/dev/null 2>&1");
    remove_tree($n2_datadir) if -d $n2_datadir;
}

# A non-spock object depending on spock must stop the run before anything is dropped.
system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
    'CREATE VIEW v083 AS SELECT * FROM spock.node';
{
    my ($rc, $out) = run_scs();
    isnt($rc, 0, 'a dependent object makes the utility fail');
    like($out, qr/depend on it and would be collaterally dropped.*v083/s,
         'the dependent object is named');
    is(provider_slots(), '0', 'the failed run left no slot on the provider');
    remove_tree($n2_datadir) if -d $n2_datadir;
}
system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
    'DROP VIEW v083';

# The clone of a source with an enabled native subscription would start
# consuming from that subscription's upstream once promoted.  The plain path
# must refuse it, as --bidirectional does, before it creates a slot.
{
    system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
        'CREATE PUBLICATION p083';
    system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
        "SELECT pg_create_logical_replication_slot('native083', 'pgoutput')";
    system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
        "CREATE SUBSCRIPTION s083 CONNECTION '$n1_dsn' PUBLICATION p083 "
        . "WITH (create_slot = false, slot_name = 'native083', copy_data = false)";

    my ($rc, $out) = run_scs();
    isnt($rc, 0, 'an enabled native subscription on the provider makes the utility fail');
    like($out, qr/no enabled native \(non-spock\) logical subscriptions.*s083/s,
         'the native subscription is named');
    is(provider_slots(), '0', 'the failed run left no slot on the provider');
    remove_tree($n2_datadir) if -d $n2_datadir;

    system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
        'ALTER SUBSCRIPTION s083 DISABLE';
    system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
        'ALTER SUBSCRIPTION s083 SET (slot_name = NONE)';
    system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
        'DROP SUBSCRIPTION s083';
    for (1 .. 20) {
        last if system("$pg_bin/psql -q -X -p $n1_port -d $dbname -c "
                       . "\"SELECT pg_drop_replication_slot('native083')\" "
                       . ">/dev/null 2>&1") == 0;
        sleep(1);
    }
    system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
        'DROP PUBLICATION p083';
}

# SIGTERM while the utility waits: it must clean up from the main flow,
# drop the provider slot and stop the new node.
{
    my $cpaused = "${n2_datadir}.spock_bidir_test_paused";
    my $clog    = "$log_dir/scs_cancel.log";
    unlink($clog, $cpaused);

    my $cpid = fork();
    die "fork() failed: $!" unless defined $cpid;
    if ($cpid == 0) {
        open(my $fh, '>>', $clog) or die $!;
        open(STDOUT, '>&', $fh) or die $!;
        open(STDERR, '>&', $fh) or die $!;
        $ENV{SPOCK_CREATE_SUBSCRIBER_TEST_PAUSE_BEFORE} = 'subscribe_enable';
        setpgrp(0, 0);    # own group, so END can stop it if a check dies
        exec($SCS_BIN,
             '--pgdata',          $n2_datadir,
             '--subscriber-name', 'n2',
             '--provider-dsn',    $n1_dsn,
             '--subscriber-dsn',  $n2_dsn,
             '--postgresql-conf', $n2_conf) or POSIX::_exit(127);
    }
    track_child($cpid);

    my $creached = 0;
    for (1 .. 120) {
        if (-e $cpaused) { $creached = 1; last; }
        last if waitpid($cpid, WNOHANG) == $cpid;
        sleep(1);
    }
    ok($creached, 'utility reached the pause')
        or do { diag(`tail -30 $clog`); done_testing(); exit 1; };
    is(provider_slots(), '1', 'the plain path holds a provider slot while paused');

    kill('TERM', $cpid);
    my $crc;
    for (1 .. 60) {
        if (waitpid($cpid, WNOHANG) == $cpid) { $crc = $? >> 8; last; }
        sleep(1);
    }
    terminate_child($cpid) unless defined $crc;
    is($crc, 1, 'SIGTERM makes the utility exit with status 1');
    open my $lf, '<', $clog or die $!;
    local $/;
    my $log = <$lf>;
    close $lf;
    like($log, qr/Canceling\.\.\./, 'the cancellation is reported');
    is(provider_slots(), '0', 'the cancelled run dropped its provider slot');
    ok(!-e "$n2_datadir/postmaster.pid", 'the new node was stopped');
    unlink($cpaused);
    remove_tree($n2_datadir) if -d $n2_datadir;
}

# SIGTERM, or SIGHUP from a dropped ssh session, while pg_basebackup is running:
# the utility must not wait for the backup to finish (hours, on a large
# provider).  The backup is throttled to the minimum rate so that it is
# certainly still running.
for my $sig (qw(TERM HUP)) {
    my $blog = "$log_dir/scs_cancel_backup_$sig.log";
    unlink($blog);

    my $bpid = fork();
    die "fork() failed: $!" unless defined $bpid;
    if ($bpid == 0) {
        open(my $fh, '>>', $blog) or die $!;
        open(STDOUT, '>&', $fh) or die $!;
        open(STDERR, '>&', $fh) or die $!;
        $SIG{HUP} = 'DEFAULT';    # the tool keeps SIGHUP ignored when started under nohup
        setpgrp(0, 0);    # own group, so END can stop it if a check dies
        exec($SCS_BIN,
             '--pgdata',                $n2_datadir,
             '--subscriber-name',       'n2',
             '--provider-dsn',          $n1_dsn,
             '--subscriber-dsn',        $n2_dsn,
             '--postgresql-conf',       $n2_conf,
             '--extra-basebackup-args', '--max-rate=32') or POSIX::_exit(127);
    }
    track_child($bpid);

    my $copying = 0;
    for (1 .. 120) {
        if (-d "$n2_datadir/base") { $copying = 1; last; }
        last if waitpid($bpid, WNOHANG) == $bpid;
        sleep(1);
    }
    ok($copying, "the base backup is copying data (SIG$sig)")
        or do { diag(`tail -30 $blog`); terminate_child($bpid); done_testing(); exit 1; };
    sleep(2);
    is(waitpid($bpid, WNOHANG), 0, "the throttled backup is still running (SIG$sig)");
    is(provider_slots(), '1', "the provider slot exists during the backup (SIG$sig)");

    my $t0 = time();
    kill($sig, $bpid);
    my $brc;
    for (1 .. 60) {
        if (waitpid($bpid, WNOHANG) == $bpid) { $brc = $? >> 8; last; }
        sleep(1);
    }
    my $took = time() - $t0;
    terminate_child($bpid) unless defined $brc;
    is($brc, 1, "SIG$sig during the base backup makes the utility exit with status 1");
    cmp_ok($took, '<', 20, "the utility stopped within ${took}s, not at the end of the backup (SIG$sig)");

    open my $blf, '<', $blog or die $!;
    my $blogtext = do { local $/; <$blf> };
    close $blf;
    like($blogtext, qr/Canceling\.\.\./, "the cancellation is reported (SIG$sig)");
    is(provider_slots(), '0', "the cancelled run dropped its provider slot (SIG$sig)");
    my $left = `ps -axo command | grep -c '[m]ax-rate=32'`;
    chomp $left;
    is($left, '0', "no pg_basebackup is left running (SIG$sig)");
    remove_tree($n2_datadir) if -d $n2_datadir;
}

# A provider slot that max_slot_wal_keep_size invalidated while the base backup
# was taken is still listed; the run must stop with that reason before it
# enables the subscription, not report success and leave an apply worker that
# fails in START_REPLICATION for ever.
{
    my $ipaused = "${n2_datadir}.spock_bidir_test_paused";
    my $iresume = "${n2_datadir}.spock_bidir_test_resume";
    my $ilog    = "$log_dir/scs_invalidated_slot.log";
    unlink($ilog, $ipaused, $iresume);

    my $ipid = fork();
    die "fork() failed: $!" unless defined $ipid;
    if ($ipid == 0) {
        open(my $fh, '>>', $ilog) or die $!;
        open(STDOUT, '>&', $fh) or die $!;
        open(STDERR, '>&', $fh) or die $!;
        $ENV{SPOCK_CREATE_SUBSCRIBER_TEST_PAUSE_BEFORE} = 'subscribe_enable';
        setpgrp(0, 0);
        exec($SCS_BIN,
             '--pgdata',          $n2_datadir,
             '--subscriber-name', 'n2',
             '--provider-dsn',    $n1_dsn,
             '--subscriber-dsn',  $n2_dsn,
             '--postgresql-conf', $n2_conf) or POSIX::_exit(127);
    }
    track_child($ipid);

    my $ireached = 0;
    for (1 .. 120) {
        if (-e $ipaused) { $ireached = 1; last; }
        last if waitpid($ipid, WNOHANG) == $ipid;
        sleep(1);
    }
    ok($ireached, 'utility reached the pause before enabling the subscription')
        or do { diag(`tail -30 $ilog`); terminate_child($ipid); done_testing(); exit 1; };

    # Let the provider remove the WAL the slot holds.
    system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
        "ALTER SYSTEM SET max_slot_wal_keep_size = '16MB'";
    system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
        'SELECT pg_reload_conf()';
    my $status = '';
    my $batch  = 0;
    for my $round (1 .. 10) {
        for (1 .. 4) {
            system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
                "INSERT INTO t083 SELECT g + 1000000 + 10000 * " . $batch++ . ", 'wal' FROM generate_series(1, 2000) g";
            system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
                'SELECT pg_switch_wal()';
        }
        system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
            'CHECKPOINT';
        $status = scalar_query(1, "SELECT wal_status FROM pg_replication_slots"
                                . " WHERE slot_type = 'logical' AND plugin = 'spock_output'");
        last if $status eq 'lost';
    }
    is($status, 'lost', 'the provider invalidated the slot while the utility was paused');

    open(my $irf, '>', $iresume) or die $!;
    close($irf);
    my $irc;
    for (1 .. 120) {
        my $r = waitpid($ipid, WNOHANG);
        if ($r == $ipid) { $irc = $? >> 8; last; }
        sleep(1);
    }
    terminate_child($ipid) unless defined $irc;
    isnt($irc, 0, 'an invalidated provider slot makes the utility fail');
    {
        open my $lf, '<', $ilog or die $!;
        local $/;
        my $log = <$lf>;
        close $lf;
        like($log, qr/replication slot ".*" on the provider was invalidated \(wal_status is "lost"\).*max_slot_wal_keep_size/s,
             'the failure names the invalidated slot and its likely cause');
    }
    is(provider_slots(), '0', 'the failed run dropped its provider slot');

    system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
        'ALTER SYSTEM RESET max_slot_wal_keep_size';
    system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
        'SELECT pg_reload_conf()';
    system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
        "DELETE FROM t083 WHERE id > 100";
    unlink($ipaused, $iresume);
    remove_tree($n2_datadir) if -d $n2_datadir;
}

my $paused = "${n2_datadir}.spock_bidir_test_paused";
my $resume = "${n2_datadir}.spock_bidir_test_resume";
my $scs_log = "$log_dir/scs_enable_order.log";
unlink($scs_log, $paused, $resume);

my $pid = fork();
die "fork() failed: $!" unless defined $pid;
if ($pid == 0) {
    open(my $fh, '>>', $scs_log) or die $!;
    open(STDOUT, '>&', $fh) or die $!;
    open(STDERR, '>&', $fh) or die $!;
    $ENV{SPOCK_CREATE_SUBSCRIBER_TEST_PAUSE_BEFORE} = 'subscribe_enable';
    setpgrp(0, 0);    # own group, so END can stop it if a check dies
    exec($SCS_BIN,
         '--pgdata',          $n2_datadir,
         '--subscriber-name', 'n2',
         '--provider-dsn',    $n1_dsn,
         '--subscriber-dsn',  $n2_dsn,
         '--postgresql-conf', $n2_conf) or POSIX::_exit(127);
}
track_child($pid);

my $reached = 0;
for (1 .. 120) {
    if (-e $paused) { $reached = 1; last; }
    last if waitpid($pid, WNOHANG) == $pid;
    sleep(1);
}
ok($reached, 'utility reached the pause before enabling the subscription')
    or do { diag(`tail -30 $scs_log`); done_testing(); exit 1; };

# The restore point the utility created: the provider logs its LSN, and the
# utility names it in its own output.
my $restore_lsn;
{
    open my $lf, '<', $scs_log or die $!;
    my $out = do { local $/; <$lf> };
    close $lf;
    my ($name) = $out =~ /restore point "(spock_create_subscriber_[0-9a-f]+_[0-9a-f]+_[0-9a-f]+)"/;
    ok(defined $name, 'the utility named its restore point');
    open my $pl, '<', node_logfile(1) or die $!;
    my $plog = do { local $/; <$pl> };
    close $pl;
    ($restore_lsn) = $plog =~ /restore point "\Q$name\E" created at ([0-9A-F]+\/[0-9A-F]+)/ if defined $name;
    ok(defined $restore_lsn, 'the provider logged the LSN of that restore point');
}

# A row committed on the provider after the restore point: the paused
# utility holds the subscription disabled, so it must not have reached the
# new node yet, and it must arrive exactly once after the resume.
system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
    "INSERT INTO t083 VALUES (500, 'paused')";

is(n2_query("SELECT sub_enabled FROM spock.subscription"), 'f',
   'subscription is disabled while the origin is being positioned');
is(n2_query("SELECT sync_status FROM spock.local_sync_status"), 'r',
   'local sync status is READY, not INIT');
is(n2_query("SELECT count(*) FROM pg_replication_origin"), '1',
   'replication origin exists');
is(n2_query("SELECT remote_lsn FROM pg_replication_origin_status"
          . " WHERE remote_lsn <> '0/0'"), $restore_lsn // 'no restore LSN',
   'origin is positioned exactly at the restore point');
is(scalar_query(1, "SELECT count(*) FROM pg_replication_slots"
                 . " WHERE slot_type = 'logical' AND NOT active"
                 . " AND plugin = 'spock_output'"), '1',
   'provider slot is still there and inactive');
is(scalar_query(1, "SELECT confirmed_flush_lsn < '" . ($restore_lsn // '0/0')
                 . "'::pg_lsn FROM pg_replication_slots"
                 . " WHERE plugin = 'spock_output'"), 't',
   'provider slot predates the restore point: it was not dropped and recreated');
is(n2_query("SELECT count(*) FROM t083 WHERE id = 500"), '0',
   'the row committed after the restore point is not on the new node yet');

open(my $rf, '>', $resume) or die $!;
close($rf);

my $deadline = time() + 120;
my $rc;
while (time() < $deadline) {
    my $r = waitpid($pid, WNOHANG);
    if ($r == $pid) { $rc = ($? & 127) ? 128 + ($? & 127) : ($? >> 8); last; }
    sleep(1);
}
terminate_child($pid) unless defined $rc;
is($rc, 0, 'utility finished successfully') or diag(`tail -30 $scs_log`);

{
    open my $lf, '<', $scs_log or die $!;
    local $/;
    my $log = <$lf>;
    close $lf;
    like($log, qr/restore point "spock_create_subscriber_[0-9a-f]{13}_[0-9a-f]+_[0-9a-f]+"/,
         'the restore point name carries a per-run suffix');
}

is(n2_query("SELECT sub_enabled FROM spock.subscription"), 't',
   'subscription is enabled after the resume');
is(n2_query("SELECT count(*) FROM t083 WHERE v = 'pre'"), '100',
   'pre-existing rows are present exactly once');
my $paused_row = '0';
for (1 .. 30) {
    $paused_row = n2_query("SELECT count(*) FROM t083 WHERE id = 500");
    last if $paused_row eq '1';
    sleep(1);
}
is($paused_row, '1', 'the row committed while the utility was paused arrives, once');

system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
    "INSERT INTO t083 VALUES (1000, 'post')";
my $got = '0';
for (1 .. 30) {
    $got = n2_query("SELECT count(*) FROM t083 WHERE id = 1000");
    last if $got eq '1';
    sleep(1);
}
is($got, '1', 'a row written after the join replicates to the new node');
is(n2_query("SELECT count(*) FROM t083"), '102',
   'no row was replayed twice');

system("$pg_bin/pg_ctl -D $n2_datadir -m fast stop >/dev/null 2>&1");
remove_tree($n2_datadir);

# A transaction prepared on the provider before the restore point and
# committed after it must not leave a stale prepared copy on the clone: the
# copy would hold locks the apply worker then blocks behind.  Also runs with a
# --recovery-conf whose last line has no newline (the recovery target lines
# are appended after it, and would otherwise be swallowed by its comment).
{
    my $n1_dd = $config->{node_datadirs}->[0];

    for (1 .. 20) {
        last if scalar_query(1, "SELECT count(*) FROM pg_replication_slots "
                                . "WHERE plugin = 'spock_output' AND active") eq '0';
        sleep(1);
    }
    system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
        "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots "
        . "WHERE plugin = 'spock_output'";
    system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
        'ALTER SYSTEM SET max_prepared_transactions = 5';
    system_or_bail "$pg_bin/pg_ctl", 'restart', '-D', $n1_dd, '-m', 'fast', '-w',
        '-l', "$log_dir/n1_083_restart.log";
    ok(wait_for_pg_ready($host, $n1_port, $pg_bin, 30), 'provider restarted with prepared transactions enabled');

    my $rconf = '/tmp/tmp_spock_node_1_recovery.conf.override_083';
    open my $rf2, '>', $rconf or die $!;
    print $rf2 "primary_conninfo = '$n1_dsn'\n# last line, no trailing newline";
    close $rf2;

    my $p2paused = "${n2_datadir}.spock_bidir_test_paused";
    my $p2resume = "${n2_datadir}.spock_bidir_test_resume";
    my $p2log    = "$log_dir/scs_prepared.log";
    unlink($p2log, $p2paused, $p2resume);

    my $p2pid = fork();
    die "fork() failed: $!" unless defined $p2pid;
    if ($p2pid == 0) {
        open(my $fh, '>>', $p2log) or die $!;
        open(STDOUT, '>&', $fh) or die $!;
        open(STDERR, '>&', $fh) or die $!;
        $ENV{SPOCK_CREATE_SUBSCRIBER_TEST_PAUSE_BEFORE} = 'restore_point';
        setpgrp(0, 0);    # own process group, so the END cleanup reaches its children
        exec($SCS_BIN, '-v',
             '--pgdata',          $n2_datadir,
             '--subscriber-name', 'n2',
             '--provider-dsn',    $n1_dsn,
             '--subscriber-dsn',  $n2_dsn,
             '--postgresql-conf', $n2_conf,
             '--recovery-conf',   $rconf) or POSIX::_exit(127);
    }
    track_child($p2pid);

    my $p2reached = 0;
    for (1 .. 180) {
        if (-e $p2paused) { $p2reached = 1; last; }
        last if waitpid($p2pid, WNOHANG) == $p2pid;
        sleep(1);
    }
    ok($p2reached, 'utility reached the pause before the restore point')
        or do { diag(`tail -30 $p2log`); done_testing(); exit 1; };

    # Prepared after the slot exists and before the restore point; committed
    # only after the clone is up.
    system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
        "BEGIN; INSERT INTO t083 VALUES (2000, 'prepared'); PREPARE TRANSACTION 'px083'";
    is(scalar_query(1, "SELECT count(*) FROM pg_prepared_xacts"), '1',
       'a transaction is prepared on the provider');

    open(my $p2rf, '>', $p2resume) or die $!;
    close($p2rf);

    my $p2rc;
    for (1 .. 180) {
        my $r = waitpid($p2pid, WNOHANG);
        if ($r == $p2pid) { $p2rc = ($? & 127) ? 128 + ($? & 127) : ($? >> 8); last; }
        sleep(1);
    }
    terminate_child($p2pid) unless defined $p2rc;
    is($p2rc, 0, 'utility finished (the recovery-conf without a final newline did not stop recovery)')
        or diag(`tail -30 $p2log`);

    open my $p2lf, '<', $p2log or die $!;
    my $p2out = do { local $/; <$p2lf> };
    close $p2lf;
    like($p2out, qr/Rolling back prepared transaction 'px083' carried in the backup/,
         'the prepared copy on the clone was rolled back');
    is(n2_query("SELECT count(*) FROM pg_prepared_xacts"), '0',
       'the clone holds no prepared transaction');

    system_or_bail "$pg_bin/psql", '-q', '-p', $n1_port, '-d', $dbname, '-c',
        "COMMIT PREPARED 'px083'";
    my $got2 = '0';
    for (1 .. 60) {
        $got2 = n2_query("SELECT count(*) FROM t083 WHERE id = 2000");
        last if $got2 eq '1';
        sleep(1);
    }
    is($got2, '1', 'the transaction committed after the restore point reaches the clone by replication');

    system("$pg_bin/pg_ctl -D $n2_datadir -m fast stop >/dev/null 2>&1");
    remove_tree($n2_datadir);
    unlink($rconf, $p2paused, $p2resume);
}

unlink($n2_conf);
destroy_cluster('Destroy provider cluster');
done_testing();
