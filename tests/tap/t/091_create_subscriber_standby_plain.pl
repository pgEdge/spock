# =============================================================================
# Test: 091_create_subscriber_standby_plain.pl
#
# A stopped physical standby of a provider is converted into a one-way
# subscriber with spock_create_subscriber --pgdata, without --bidirectional.
# The standby streams through a physical replication slot, is stopped
# cleanly, and is handed to the utility as the data directory.  The utility is
# given no --postgresql-conf: the new node starts with the standby's own
# configuration.
#
#   1  a slot named by primary_slot_name that the provider does not have is
#      refused before a join slot is created
#   2  the join exits 0 on the stopped standby: the directory is reused and
#      pg_basebackup is not run, the preflight says the directory is a
#      standby and warns about its slot
#   3  rows written before the standby was taken, while it streamed and after
#      it was stopped are on the new node, and its data matches the provider's
#   4  the new node is a promoted primary and keeps replicating from the
#      provider after the join
# =============================================================================

use strict;
use warnings;
use Test::More;
use File::Path qw(remove_tree);
use lib '.';
use SpockTest qw(create_cluster destroy_cluster system_maybe get_test_config
                 scalar_query wait_for_pg_ready track_datadir);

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

create_cluster(1, 'Create the provider cluster');

my $config      = get_test_config();
my $dbname      = $config->{db_name};
my $host        = $config->{host};
my $db_user     = $config->{db_user};
my $db_password = $config->{db_password};
my $pg_bin      = $config->{pg_bin};
my $log_dir     = $config->{log_dir};
my $n1_port     = $config->{node_ports}->[0];
my $n2_port     = $n1_port + 1;

my $n1_dsn = "host=$host port=$n1_port dbname=$dbname"
           . " user=$db_user password=$db_password";
my $n2_dsn = "host=$host port=$n2_port dbname=$dbname"
           . " user=$db_user password=$db_password";
my $n2_datadir = '/tmp/tmp_spock_node_1_datadir_091_standby';
track_datadir($n2_datadir);
remove_tree($n2_datadir) if -d $n2_datadir;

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

sub q2 {
    my ($sql) = @_;
    my $out = `PGPASSWORD='$db_password' $pg_bin/psql -X -h $host -p $n2_port -U $db_user -d $dbname -t -A -c "$sql" 2>&1`;
    chomp $out;
    return $out;
}

sub wait_for_n2 {
    my ($sql, $expected, $timeout) = @_;
    for (1 .. $timeout) {
        return 1 if q2($sql) eq $expected;
        sleep(1);
    }
    return 0;
}

my $COUNT  = 'SELECT count(*) FROM t091';
my $DIGEST = q{SELECT md5(string_agg(id || phase, ',' ORDER BY id)) FROM t091};

ok(psql_on($n1_port, 'CREATE TABLE t091 (id int PRIMARY KEY, phase text)'),
   'table created on the provider');
ok(psql_on($n1_port,
           "INSERT INTO t091 SELECT g, 'before' FROM generate_series(1, 300) g"),
   'rows written before the standby is taken');

# A streaming standby through a physical slot.
{
    local $ENV{PGPASSWORD} = $db_password;
    is(system("$pg_bin/pg_basebackup -D '$n2_datadir' -d '$n1_dsn' -X stream " .
              "-c fast -R -C -S sb_091 > /dev/null 2>&1"), 0,
       'pg_basebackup -R of the provider, with slot sb_091');
}
is(system("$pg_bin/pg_ctl start -D '$n2_datadir' -w -s " .
          "-o '-p $n2_port -c log_filename=standby_091.log' " .
          "-l '$log_dir/standby_091.out' > /dev/null 2>&1"), 0, 'standby started');
ok(wait_for_pg_ready($host, $n2_port, $pg_bin, 30), 'standby accepts connections');
is(q2('SELECT pg_is_in_recovery()'), 't', 'it is in recovery');
ok(psql_on($n1_port,
           "INSERT INTO t091 SELECT g, 'streamed' FROM generate_series(301, 400) g"),
   'rows written while the standby streams');
ok(wait_for_n2($COUNT, '400', 60), 'the standby replays them');

is(system("$pg_bin/pg_ctl stop -D '$n2_datadir' -m fast -w -s > /dev/null 2>&1"), 0,
   'standby stopped cleanly');
ok(psql_on($n1_port,
           "INSERT INTO t091 SELECT g, 'after_stop' FROM generate_series(401, 500) g"),
   'rows written after the standby was stopped');
ok(psql_on($n1_port, "UPDATE t091 SET phase = 'updated' WHERE id BETWEEN 1 AND 20"),
   'rows the standby holds updated after the stop');
ok(psql_on($n1_port, "DELETE FROM t091 WHERE id BETWEEN 281 AND 300"),
   'rows the standby holds deleted after the stop');

sub join_n2 {
    my (@extra) = @_;
    my $cmd = join(' ', map { "'$_'" } (
        $SCS_BIN, '--pgdata', $n2_datadir, '--subscriber-name', 'n2',
        '--provider-dsn', $n1_dsn, '--subscriber-dsn', $n2_dsn, @extra));
    my $log = '/tmp/tmp_spock_091_join.out';
    my $rc  = system("$cmd > '$log' 2>&1 < /dev/null") >> 8;
    return ($rc, slurp($log));
}

# 1. A slot the provider does not have.
note('Testing: a slot the provider does not have is refused');
{
    my $override = '/tmp/tmp_spock_node_1_auto.conf.override_091';
    open my $of, '>', $override or die $!;
    print $of "primary_slot_name = 'sb_missing_091'\n";
    close $of;
    my ($rc, $out) = join_n2('--postgresql-auto-conf', $override);
    isnt($rc, 0, 'join refused');
    like($out, qr/physical replication slot "sb_missing_091", specified by primary_slot_name, does not exist on the source/,
         'the refusal names the slot');
    unlike($out, qr/Creating replication slot in database/,
           'the refusal came before any join slot was created');
    is(scalar_query(1, "SELECT count(*) FROM pg_replication_slots " .
                       "WHERE slot_type = 'logical' AND plugin = 'spock_output'"), '0',
       'no join slot was left on the provider');
    unlink($override);
}

# 1b. A configuration override that is the directory's own file would be
# truncated, or appended to itself, by the copy.
note('Testing: an override that is the directory\'s own configuration file is refused');
for my $opt (['--postgresql-conf', 'postgresql.conf'],
             ['--postgresql-auto-conf', 'postgresql.auto.conf']) {
    my ($flag, $file) = @$opt;
    my $path   = "$n2_datadir/$file";
    my $before = slurp($path);
    my ($rc, $out) = join_n2($flag, $path);
    isnt($rc, 0, "join refused for $flag naming the directory's own file");
    like($out, qr/cannot copy ".*\Q$file\E" onto itself|names the new node's own postgresql\.auto\.conf/,
         "the refusal says the file would be copied onto itself ($flag)");
    is(slurp($path), $before, "the file is unchanged ($flag)");
    is(scalar_query(1, "SELECT count(*) FROM pg_replication_slots " .
                       "WHERE slot_type = 'logical' AND plugin = 'spock_output'"), '0',
       "no join slot was left on the provider ($flag)");
}

# 2. The join.  Only the port and the log file differ from the provider's
# configuration in the directory, because both nodes share this host.
note('Testing: the stopped standby is converted without --bidirectional');
{
    open my $pc, '>>', "$n2_datadir/postgresql.conf" or die $!;
    print $pc "\nport = $n2_port\nlog_filename = '00${n2_port}.log'\n";
    close $pc;
}
my ($rc, $out) = join_n2('-v', '-v');
is($rc, 0, 'join on the stopped standby exits 0') or diag("output:\n$out");
like($out, qr/Reusing existing data directory/, 'the standby directory was reused');
unlike($out, qr/Running pg_basebackup/, 'pg_basebackup was not run');
like($out, qr/is a physical standby; it will be replayed up to the restore point on the source and then promoted/,
     'the preflight says the directory is a standby');
like($out, qr/WARNING: .*physical replication slot "sb_091", which exists on the source/s,
     'the preflight warns about the standby slot');

ok(wait_for_pg_ready($host, $n2_port, $pg_bin, 30), 'the new node is running');
is(q2('SELECT pg_is_in_recovery()'), 'f', 'it is not in recovery');
is(q2('SELECT count(*) FROM spock.subscription WHERE sub_enabled'), '1',
   'it has one enabled subscription');

# 3. What the new node holds.
note('Testing: rows from every phase are on the new node');
ok(wait_for_n2($COUNT, scalar_query(1, $COUNT), 60), 'the new node holds the provider\'s rows');
for my $phase (['before', 260], ['updated', 20], ['streamed', 100],
               ['after_stop', 100]) {
    my ($name, $n) = @$phase;
    is(q2("SELECT count(*) FROM t091 WHERE phase = '$name'"), $n,
       "the new node holds $n '$name' rows");
}
is(q2("SELECT count(*) FROM t091 WHERE id BETWEEN 281 AND 300"), '0',
   'the rows deleted after the stop are gone');
is(q2($DIGEST), scalar_query(1, $DIGEST), 'the new node and the provider hold identical data');

# 4. It stays a primary and keeps replicating.
ok(!-e "$n2_datadir/standby.signal", 'no standby.signal');
ok(!-e "$n2_datadir/recovery.signal", 'no recovery.signal');
ok(psql_on($n1_port,
           "INSERT INTO t091 SELECT g, 'after_join' FROM generate_series(501, 600) g"),
   'rows written on the provider after the join');
ok(wait_for_n2("SELECT count(*) FROM t091 WHERE phase = 'after_join'", '100', 60),
   'they reach the new node');
ok(psql_on($n1_port, "SELECT pg_drop_replication_slot('sb_091')"),
   'the standby slot is dropped by hand, as the warning says');

system_maybe "$pg_bin/pg_ctl", 'stop', '-D', $n2_datadir, '-m', 'immediate';
remove_tree($n2_datadir);
destroy_cluster('Cleanup');

done_testing();
