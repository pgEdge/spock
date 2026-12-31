# =============================================================================
# Test: 090_create_subscriber_physical_standby.pl
#
# A physical standby of one node of a running two-node bidirectional cluster is
# converted into the third node with spock_create_subscriber --bidirectional
# --pgdata.  The standby is an ordinary streaming standby (pg_basebackup -R -S)
# that streams through a physical replication slot, is kept running while the
# cluster takes writes, then is stopped cleanly and handed to the utility as
# the data directory.  The utility is given no --postgresql-conf: the new node
# starts with the standby's own configuration.
#
#   1  a running standby is refused and left running and untouched
#   2  a slot named by primary_slot_name that the source cannot use is
#      refused before any slot, record or change is made: one that does not
#      exist, and one that is a logical slot.  An empty primary_slot_name
#      supplied with --postgresql-auto-conf clears the standby's slot, so
#      the slot is no longer looked at
#   3  after a clean stop, the join exits 0 on the directory, which is
#      reused: pg_basebackup is not run.  The preflight says the directory is
#      a standby and warns about its physical slot, which the join leaves on
#      the source
#   4  rows written before the standby was taken, while it streamed, after it
#      was stopped, and while the join ran, on the source and on the other
#      peer, are present on the new node, rows updated and deleted after the
#      stop are updated and gone, and the new node's data matches the source's
#   5  the new node is a promoted primary: no standby.signal or
#      recovery.signal, not in recovery, no recovery_target_* settings or
#      source password left in postgresql.auto.conf, and it stays a primary
#      across a restart
#   6  replication is bidirectional with both existing nodes afterwards, and
#      the source and the other peer still replicate between themselves
# =============================================================================

use strict;
use warnings;
use Test::More;
use File::Path qw(remove_tree);
use Time::HiRes qw(time usleep);
use POSIX qw(_exit);
use lib '.';
use SpockTest qw(create_cluster cross_wire destroy_cluster
                 system_maybe get_test_config scalar_query
                 wait_for_pg_ready wait_for_sub_status
                 track_datadir track_child);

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

# =============================================================================
# SETUP: two-node bidirectional cluster
# =============================================================================
create_cluster(2, 'Create bidirectional 2-node cluster');

my $config      = get_test_config();
my $node_ports  = $config->{node_ports};
my $dbname      = $config->{db_name};
my $host        = $config->{host};
my $db_user     = $config->{db_user};
my $db_password = $config->{db_password};
my $pg_bin      = $config->{pg_bin};
my $log_dir     = $config->{log_dir};
my $n1_port     = $node_ports->[0];
my $n2_port     = $node_ports->[1];

my $n1_dsn = "host=$host port=$n1_port dbname=$dbname"
           . " user=$db_user password=$db_password";
my $n2_dsn = "host=$host port=$n2_port dbname=$dbname"
           . " user=$db_user password=$db_password";

cross_wire(2, ['n1', 'n2'], 'Cross-wire n1 <-> n2 bidirectionally');

# The standby will become node 3 and keeps its port, so one DSN serves it both
# as a standby and as the new node.
my $n3_port    = $n2_port + 1;
my $n3_datadir = '/tmp/tmp_spock_node_3_datadir_090_standby';
my $n3_sidecar = "${n3_datadir}.spock_bidir_pending.json";
track_datadir($n3_datadir);
my $n3_dsn     = "host=$host port=$n3_port dbname=$dbname"
               . " user=$db_user password=$db_password";
remove_tree($n3_datadir) if -d $n3_datadir;
unlink($n3_sidecar) if -f $n3_sidecar;

sub psql_on {
    my ($port, $sql) = @_;
    local $ENV{PGPASSWORD} = $db_password;
    return system("$pg_bin/psql", '-X', '-q', '-v', 'ON_ERROR_STOP=1',
                  '-h', $host, '-p', $port, '-U', $db_user, '-d', $dbname,
                  '-c', $sql) == 0;
}

sub slurp {
    my ($path) = @_;
    return '' unless -f $path;
    open my $fh, '<', $path or die "cannot read $path: $!";
    local $/;
    my $c = <$fh>;
    close $fh;
    return $c // '';
}

sub write_file {
    my ($path, $content) = @_;
    open my $fh, '>', $path or die "cannot write $path: $!";
    print $fh $content;
    close $fh;
}

# Zero outbound lag on every node: check_preconditions() requires it on the
# source, and the row counts below are only comparable once it holds.
sub wait_for_zero_lag {
    my ($timeout, @nodes) = @_;
    for my $node (@nodes) {
        my $ok = 0;
        for (1 .. $timeout) {
            my $lag = scalar_query($node,
                "SELECT COUNT(*) FROM pg_replication_slots" .
                " WHERE slot_type = 'logical' AND plugin = 'spock_output'" .
                " AND (confirmed_flush_lsn IS NULL" .
                " OR confirmed_flush_lsn < pg_current_wal_lsn())");
            if (defined $lag && $lag eq '0') { $ok = 1; last; }
            sleep(1);
        }
        return 0 unless $ok;
    }
    return 1;
}

# Wait until a query on a node returns $expected.
sub wait_for_value {
    my ($node, $sql, $expected, $timeout) = @_;
    for (1 .. $timeout) {
        my $v = scalar_query($node, $sql);
        return 1 if defined $v && $v eq $expected;
        sleep(1);
    }
    return 0;
}

my $COUNT  = 'SELECT count(*) FROM t090';
my $DIGEST = q{SELECT md5(string_agg(id || origin || phase, ',' ORDER BY id)) FROM t090};

# =============================================================================
# 1. Data before the standby exists: DDL on n1 replicates to n2
# =============================================================================
ok(psql_on($n1_port, 'CREATE TABLE t090 (id int PRIMARY KEY, origin text, ' .
                     'phase text, ts timestamptz DEFAULT clock_timestamp())'),
   'table created on n1');
ok(wait_for_value(2, "SELECT count(*) FROM pg_class WHERE relname = 't090'", '1', 30),
   'table replicated to n2');
ok(psql_on($n1_port,
           "INSERT INTO t090 (id, origin, phase) " .
           "SELECT g, 'n1', 'before' FROM generate_series(1, 500) g"),
   'rows written on n1 before the standby is taken');
ok(psql_on($n2_port,
           "INSERT INTO t090 (id, origin, phase) " .
           "SELECT g, 'n2', 'before' FROM generate_series(1001, 1500) g"),
   'rows written on n2 before the standby is taken');
ok(wait_for_value(1, $COUNT, '1000', 60) && wait_for_value(2, $COUNT, '1000', 60),
   'both nodes hold the 1000 rows');
ok(wait_for_zero_lag(60, 1, 2), 'replication drained');

# =============================================================================
# 2. A streaming physical standby of n1, through a physical slot
# =============================================================================
note('Testing: a physical standby of n1 is attached and streams');

{
    local $ENV{PGPASSWORD} = $db_password;
    is(system("$pg_bin/pg_basebackup -D '$n3_datadir' -d '$n1_dsn' -X stream " .
              "-c fast -R -C -S sb_090 > /dev/null 2>&1"), 0,
       'pg_basebackup -R of n1 taken as the standby data directory, with slot sb_090');
}
ok(-e "$n3_datadir/standby.signal", 'the copy is configured as a standby');
is(scalar_query(1, "SELECT count(*) FROM pg_replication_slots " .
                   "WHERE slot_name = 'sb_090' AND slot_type = 'physical'"), '1',
   'the standby owns physical slot sb_090 on n1');

# The copy inherits n1's configuration; until it is converted the port and the
# log file are overridden on the command line.
is(system("$pg_bin/pg_ctl start -D '$n3_datadir' -w -s " .
          "-o '-p $n3_port -c log_filename=standby_090.log' " .
          "-l '$log_dir/standby_090.out' > /dev/null 2>&1"), 0,
   'standby started');
ok(wait_for_pg_ready($host, $n3_port, $pg_bin, 30), 'standby accepts connections');
is(scalar_query(3, 'SELECT pg_is_in_recovery()'), 't', 'it is in recovery');
is(scalar_query(1, "SELECT count(*) FROM pg_stat_replication " .
                   "WHERE application_name = 'walreceiver'"), '1',
   'n1 sees it as a streaming standby');

ok(psql_on($n1_port,
           "INSERT INTO t090 (id, origin, phase) " .
           "SELECT g, 'n1', 'streamed' FROM generate_series(2001, 2300) g"),
   'rows written on n1 while the standby streams');
ok(wait_for_value(3, $COUNT, '1300', 60),
   'the standby replays them (1000 + 300 rows)');

# =============================================================================
# 3. A running standby is refused and left alone
# =============================================================================
note('Testing: the utility refuses a data directory whose postmaster is running');

my @scs_join = (
    $SCS_BIN, '--bidirectional',
    '--pgdata',          $n3_datadir,
    '--subscriber-name', 'n3',
    '--provider-dsn',    $n1_dsn,
    '--subscriber-dsn',  $n3_dsn,
);

sub join_n3 {
    my (@extra) = @_;
    my $cmd = join(' ', map { "'$_'" } (@scs_join, @extra));
    my $log = '/tmp/tmp_spock_090_join.out';
    my $rc  = system("$cmd > '$log' 2>&1 < /dev/null") >> 8;
    return ($rc, slurp($log));
}

sub assert_nothing_created {
    my ($what) = @_;
    is(scalar_query(1, "SELECT count(*) FROM pg_replication_slots " .
                       "WHERE slot_name LIKE 'spk_%n3%'"), '0',
       "$what: no join slot was created on the source");
    ok(!-e $n3_sidecar, "$what: no pending-cleanup record was created");
}

{
    my ($rc, $out) = join_n3();
    isnt($rc, 0, 'join on a running standby is refused');
    like($out, qr/a postmaster \(pid \d+\) is running from data directory/,
         'the refusal names the running postmaster');
    is(scalar_query(3, 'SELECT pg_is_in_recovery()'), 't',
       'the standby is still running and still in recovery');
    assert_nothing_created('running standby');
}

# =============================================================================
# 4. Stop the standby; the cluster keeps taking writes, including changes to
#    rows the standby already holds
# =============================================================================
note('Testing: the standby is stopped; n1 and n2 keep writing');

is(system("$pg_bin/pg_ctl stop -D '$n3_datadir' -m fast -w -s > /dev/null 2>&1"), 0,
   'standby stopped cleanly');
ok(!-e "$n3_datadir/postmaster.pid", 'no postmaster left in the directory');

ok(psql_on($n1_port,
           "INSERT INTO t090 (id, origin, phase) " .
           "SELECT g, 'n1', 'after_stop' FROM generate_series(3001, 3200) g"),
   'rows written on n1 after the standby was stopped');
ok(psql_on($n2_port,
           "INSERT INTO t090 (id, origin, phase) " .
           "SELECT g, 'n2', 'after_stop' FROM generate_series(4001, 4200) g"),
   'rows written on n2 after the standby was stopped');
ok(psql_on($n1_port, "UPDATE t090 SET phase = 'updated' WHERE id BETWEEN 1 AND 50"),
   "n1 updates 50 of its own rows that the standby holds");
ok(psql_on($n2_port, "DELETE FROM t090 WHERE id BETWEEN 1451 AND 1500"),
   "n2 deletes 50 of its own rows that the standby holds");
ok(wait_for_value(1, $COUNT, '1650', 60) && wait_for_value(2, $COUNT, '1650', 60),
   'n1 and n2 each hold 1650 rows');
ok(wait_for_zero_lag(60, 1, 2), 'replication drained before the join');

# =============================================================================
# 5. Slots the source cannot use are refused before anything is created
# =============================================================================
note('Testing: a slot named by primary_slot_name that the source cannot use is refused');

{
    my $override = '/tmp/tmp_spock_node_3_auto.conf.override_090';

    write_file($override, "primary_slot_name = 'sb_missing_090'\n");
    my ($rc, $out) = join_n3('--postgresql-auto-conf', $override);
    isnt($rc, 0, 'a slot the source does not have: join refused');
    like($out, qr/physical replication slot "sb_missing_090", specified by primary_slot_name, does not exist on the source/,
         'the refusal names the slot');
    unlike($out, qr/Running pg_basebackup|Creating source replication slot/,
           'nothing was started');
    assert_nothing_created('missing slot');
    ok(!-e "$n3_datadir/postmaster.pid", 'missing slot: the standby directory was not started');

    my $logical = scalar_query(1, "SELECT slot_name FROM pg_replication_slots " .
                                  "WHERE slot_type = 'logical' LIMIT 1");
    isnt($logical, '', 'n1 has a logical slot to name');
    write_file($override, "primary_slot_name = '$logical'\n");
    ($rc, $out) = join_n3('--postgresql-auto-conf', $override);
    isnt($rc, 0, 'a logical slot: join refused');
    like($out, qr/replication slot "\Q$logical\E", specified by primary_slot_name, is not a physical slot/,
         'the refusal says it is not a physical slot');
    assert_nothing_created('logical slot');

    # An empty value in the appended file wins over the slot the standby's own
    # postgresql.auto.conf names, so that slot is not looked at: no warning
    # about sb_090, and the run goes on until the next check.  Pointing
    # --subscriber-dsn at n2, which is listening, makes that check fail
    # without creating anything.
    write_file($override, "primary_slot_name = ''\n");
    ($rc, $out) = join_n3('--postgresql-auto-conf', $override,
                          '--subscriber-dsn', $n2_dsn);
    isnt($rc, 0, 'an empty primary_slot_name: the run goes on to the next check, which fails');
    like($out, qr/a server is already listening at --subscriber-dsn/,
         'it failed at the subscriber DSN check, past the slot check');
    unlike($out, qr/sb_090|sb_missing_090/,
           'an empty primary_slot_name clears the slot: neither slot is mentioned');
    assert_nothing_created('empty slot name');

    unlink($override);
}

# =============================================================================
# 6. Convert the stopped standby into node 3, with writes during the join
# =============================================================================
note('Testing: the stopped standby is joined as n3 while n1 and n2 keep writing');

# The new node starts with the standby's own configuration; only the port and
# the log file differ from n1's, because all nodes share this host.  On its own
# host the directory would need no change at all.
{
    open my $pc, '>>', "$n3_datadir/postgresql.conf"
        or die "cannot append to $n3_datadir/postgresql.conf: $!";
    print $pc "\nport = $n3_port\nlog_filename = '00${n3_port}.log'\n";
    close $pc;
}

# A writer on n1 and n2 for as long as the join runs: it starts before the
# utility and stops when the utility has returned.  Each statement is its own
# transaction, so changes land throughout the replay to the restore point, the
# promotion and the logical catchup.
my $stop_file = '/tmp/tmp_spock_090_writer.stop';
unlink($stop_file);
my $writer = fork();
die "fork: $!" unless defined $writer;
if ($writer == 0) {
    setpgrp(0, 0);    # its own process group, so the harness can stop it
    $ENV{PGPASSWORD} = $db_password;
    my $i = 0;
    while (!-e $stop_file) {
        $i++;
        for my $w ([$n1_port, 'n1', 10000], [$n2_port, 'n2', 20000]) {
            my ($port, $origin, $base) = @$w;
            system("$pg_bin/psql", '-X', '-q', '-h', $host, '-p', $port,
                   '-U', $db_user, '-d', $dbname, '-c',
                   "INSERT INTO t090 (id, origin, phase) VALUES (" .
                   ($base + $i) . ", '$origin', 'during')");
        }
        usleep(20_000);
    }
    _exit(0);
}
track_child($writer);

my $join_start = time();
my ($join_rc, $join_out) = join_n3('-v', '-v');
my $join_end = time();
write_file($stop_file, "stop\n");
waitpid($writer, 0);
unlink($stop_file);

is($join_rc, 0, 'join on the stopped standby exits 0') or diag("output:\n$join_out");
like($join_out, qr/Reusing existing data directory/,
     'the standby directory was reused');
unlike($join_out, qr/Running pg_basebackup/, 'pg_basebackup was not run');
like($join_out, qr/is a physical standby; it will be replayed up to the restore point on the source and then promoted/,
     'the preflight says the directory is a standby');
like($join_out, qr/WARNING: .*physical replication slot "sb_090", which exists on the source.*pg_drop_replication_slot\('sb_090'\)/s,
     'the preflight warns that slot sb_090 stays on the source and how to drop it');

# Count each node's own writes: rows that replicated from the other node would
# otherwise satisfy both checks even if every insert on one of them failed.
sub during_by {
    my ($origin) = @_;
    return sprintf("SELECT count(*) FROM t090 WHERE phase = 'during' " .
                   "AND origin = '%s' " .
                   "AND ts BETWEEN to_timestamp(%.3f) AND to_timestamp(%.3f)",
                   $origin, $join_start, $join_end);
}
cmp_ok(scalar_query(1, during_by('n1')), '>=', 5, 'n1 took writes while the join ran');
cmp_ok(scalar_query(2, during_by('n2')), '>=', 5, 'n2 took writes while the join ran');

ok(wait_for_pg_ready($host, $n3_port, $pg_bin, 30), 'n3 postgres is running');
is(scalar_query(3, 'SELECT pg_is_in_recovery()'), 'f', 'n3 is not in recovery');
is(scalar_query(3, 'SHOW spock.readonly'), 'off', 'spock.readonly lifted on n3');
is(scalar_query(3, 'SELECT n.node_name FROM spock.local_node l JOIN spock.node n USING (node_id)'),
   'n3', 'n3 is a spock node, local node n3');
is(scalar_query(3, 'SELECT count(*) FROM spock.node'), '3',
   'n3 knows all three nodes');

ok(wait_for_sub_status(3, 'sub_n3_n1', 'replicating', 60),
   'n3 replicates from n1');
ok(wait_for_sub_status(3, 'sub_n3_n2', 'replicating', 60),
   'n3 replicates from n2 directly');
ok(wait_for_sub_status(1, 'sub_n1_n3', 'replicating', 60),
   'n1 replicates from n3');
ok(wait_for_sub_status(2, 'sub_n2_n3', 'replicating', 60),
   'n2 replicates from n3');

# =============================================================================
# 7. The new node holds what the cluster holds
# =============================================================================
note('Testing: rows from every phase are on n3, and its data matches the source');

ok(wait_for_zero_lag(90, 1, 2, 3), 'replication drained on all three nodes');
my $total = scalar_query(1, $COUNT);
cmp_ok($total, '>', 1650, 'the writes during the join are in the source');
ok(wait_for_value(3, $COUNT, $total, 60), "n3 holds the source's $total rows");
is(scalar_query(2, $COUNT), $total, 'n2 holds the same number of rows');

for my $phase (['before', 900], ['updated', 50], ['streamed', 300],
               ['after_stop', 400]) {
    my ($name, $n) = @$phase;
    is(scalar_query(3, "SELECT count(*) FROM t090 WHERE phase = '$name'"), $n,
       "n3 holds $n '$name' rows");
}
is(scalar_query(3, "SELECT count(*) FROM t090 WHERE id BETWEEN 1451 AND 1500"), '0',
   'the rows n2 deleted after the stop are gone from n3');
is(scalar_query(3, "SELECT count(*) FROM t090 WHERE phase = 'during'"),
   scalar_query(1, "SELECT count(*) FROM t090 WHERE phase = 'during'"),
   'n3 holds the rows written during the join');
is(scalar_query(3, $DIGEST), scalar_query(1, $DIGEST), 'n3 and n1 hold identical data');
is(scalar_query(3, $DIGEST), scalar_query(2, $DIGEST), 'n3 and n2 hold identical data');

# =============================================================================
# 8. State the new node is left in
# =============================================================================
note('Testing: the converted standby is a promoted primary with no recovery leftovers');

ok(!-e "$n3_datadir/standby.signal", 'no standby.signal');
ok(!-e "$n3_datadir/recovery.signal", 'no recovery.signal');
my $auto = slurp("$n3_datadir/postgresql.auto.conf");
unlike($auto, qr/^\s*recovery_target/m,
       'recovery_target_* settings are not left in postgresql.auto.conf');
unlike($auto, qr/\Q$db_password\E/,
       'the source password is not left in postgresql.auto.conf');
is(scalar_query(1, "SELECT count(*) FROM pg_stat_replication " .
                   "WHERE application_name = 'walreceiver'"), '0',
   'n1 no longer has a physical standby attached');
is(scalar_query(1, "SELECT active FROM pg_replication_slots WHERE slot_name = 'sb_090'"), 'f',
   'as warned, the standby slot is left on n1, inactive');
ok(psql_on($n1_port, "SELECT pg_drop_replication_slot('sb_090')"),
   'the slot is dropped by hand, as the warning says');

# =============================================================================
# 9. Bidirectional replication with every other node
# =============================================================================
note('Testing: three-way bidirectional replication after the conversion');

ok(psql_on($n3_port,
           "INSERT INTO t090 (id, origin, phase) " .
           "SELECT g, 'n3', 'after_join' FROM generate_series(5001, 5100) g"),
   'rows written on n3');
ok(psql_on($n1_port,
           "INSERT INTO t090 (id, origin, phase) " .
           "SELECT g, 'n1', 'after_join' FROM generate_series(6001, 6100) g"),
   'rows written on n1');
ok(psql_on($n2_port,
           "INSERT INTO t090 (id, origin, phase) " .
           "SELECT g, 'n2', 'after_join' FROM generate_series(7001, 7100) g"),
   'rows written on n2');
my $after_total = $total + 300;
for my $node (1, 2, 3) {
    ok(wait_for_value($node, $COUNT, $after_total, 90),
       "n$node holds $after_total rows");
    is(scalar_query($node, "SELECT count(*) FROM t090 WHERE phase = 'after_join'"),
       '300', "n$node holds the 300 post-join rows");
}
is(scalar_query(1, $DIGEST), scalar_query(3, $DIGEST), 'n1 and n3 hold identical data');
is(scalar_query(2, $DIGEST), scalar_query(3, $DIGEST), 'n2 and n3 hold identical data');

note('Testing: n3 stays a primary and keeps replicating across a restart');

is(system("$pg_bin/pg_ctl restart -D '$n3_datadir' -m fast -s " .
          "-l '$log_dir/n3_090_restart.log' > /dev/null 2>&1"), 0,
   'n3 restarted');
ok(wait_for_pg_ready($host, $n3_port, $pg_bin, 30),
   'n3 accepts connections after the restart');
is(scalar_query(3, 'SELECT pg_is_in_recovery()'), 'f',
   'n3 is still not in recovery after the restart');
ok(psql_on($n3_port, "INSERT INTO t090 (id, origin, phase) VALUES (8001, 'n3', 'after_restart')"),
   'a row written on n3 after the restart');
ok(wait_for_value(1, "SELECT count(*) FROM t090 WHERE id = 8001", '1', 60),
   'it reached n1');
ok(wait_for_value(2, "SELECT count(*) FROM t090 WHERE id = 8001", '1', 60),
   'it reached n2');

# =============================================================================
# CLEANUP
# =============================================================================
system_maybe "$pg_bin/pg_ctl", 'stop', '-D', $n3_datadir, '-m', 'immediate';
remove_tree($n3_datadir);
unlink($n3_sidecar) if -f $n3_sidecar;
destroy_cluster('Cleanup');

done_testing();
