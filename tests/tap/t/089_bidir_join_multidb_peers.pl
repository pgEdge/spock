use strict;
use warnings;
use Test::More;
use File::Path qw(remove_tree);
use lib '.';
use SpockTest qw(create_cluster cross_wire destroy_cluster system_or_bail
                 system_maybe get_test_config
                 wait_for_pg_ready output_plugin_libraries_conf
                 track_datadir);

# =============================================================================
# --bidirectional with several databases and several peers.
#
# Three nodes (n1, n2, n3) are fully meshed in two spock databases.  A fourth
# node, n4, joins both from n1: in each database it has two peers besides the
# source, so the join creates, in every database, a slot and a reverse
# subscription on each of n1, n2 and n3 and subscriptions from n4 to all three.
# Test 087 does the same with one peer; this one checks the loops over peers
# when there is more than one peer in more than one database.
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

create_cluster(3, 'Create 3-node cluster');

my $config      = get_test_config();
my $node_ports  = $config->{node_ports};
my $db1         = $config->{db_name};
my $db2         = 'mdb2';
my $host        = $config->{host};
my $db_user     = $config->{db_user};
my $db_password = $config->{db_password};
my $pg_bin      = $config->{pg_bin};
my $log_dir     = $config->{log_dir};

# Each node of a mesh of three nodes in two databases runs two apply workers
# for each database, a manager for each, the supervisor and the launcher: more
# than the default of 8 worker slots leaves on every version.  Without enough,
# some subscriptions never start.
for my $i (0 .. 2) {
    system_or_bail "$pg_bin/psql", '-X', '-p', $node_ports->[$i], '-d', 'postgres',
        '-c', "ALTER SYSTEM SET max_worker_processes = 20";
    system_or_bail "$pg_bin/pg_ctl", 'restart', '-w', '-D',
        $config->{node_datadirs}->[$i], '-m', 'fast',
        '-l', "$log_dir/n" . ($i + 1) . "_multidb_peers_mesh_restart.log";
    ok(wait_for_pg_ready($host, $node_ports->[$i], $pg_bin, 30),
       'n' . ($i + 1) . ' restarted with room for the mesh')
        or BAIL_OUT('cannot continue without the node');
}

cross_wire(3, ['n1', 'n2', 'n3'], 'Cross-wire n1, n2 and n3 in the first database');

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

# ---- the second database, fully meshed on the three nodes
for my $i (0 .. 2) {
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
for my $i (0 .. 2) {
    for my $j (0 .. 2) {
        next if $i == $j;
        my ($src, $dst) = ('n' . ($i + 1), 'n' . ($j + 1));
        system_or_bail "$pg_bin/psql", '-X', '-p', $node_ports->[$i], '-d', $db2, '-c',
            "SELECT spock.sub_create('sub_${src}_${dst}', 'host=$host dbname=$db2 "
            . "port=$node_ports->[$j] user=$db_user password=$db_password', "
            . "ARRAY['default', 'default_insert_only', 'ddl_sql'], false, false)";
    }
}
ok(wait_for(90, sub {
       for my $i (0 .. 2) {
           return 0 unless dbq($node_ports->[$i], $db2,
               "SELECT count(*) FROM spock.subscription WHERE sub_enabled") eq '2';
       }
       return 1; }),
   'the second database is meshed on all three nodes');

# ---- a table with data in each database
for my $case ([$db1, 't_one'], [$db2, 't_two']) {
    my ($db, $tbl) = @$case;
    system_or_bail "$pg_bin/psql", '-X', '-p', $node_ports->[0], '-d', $db, '-c',
        "CREATE TABLE $tbl (id int PRIMARY KEY, v text)";
    ok(wait_for(60, sub {
           dbq($node_ports->[1], $db,
               "SELECT count(*) FROM pg_tables WHERE tablename = '$tbl'") eq '1'
        && dbq($node_ports->[2], $db,
               "SELECT count(*) FROM pg_tables WHERE tablename = '$tbl'") eq '1' }),
       "$tbl reached n2 and n3 in $db");
    system_or_bail "$pg_bin/psql", '-X', '-p', $node_ports->[0], '-d', $db, '-c',
        "INSERT INTO $tbl SELECT g, 'seed' FROM generate_series(1, 100) g";
    ok(wait_for(60, sub {
           dbq($node_ports->[1], $db, "SELECT count(*) FROM $tbl") eq '100'
        && dbq($node_ports->[2], $db, "SELECT count(*) FROM $tbl") eq '100' }),
       "$tbl rows reached n2 and n3 in $db");
}

sub wait_zero_lag {
    my ($timeout) = @_;
    return wait_for($timeout, sub {
        for my $i (0 .. 2) {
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
sub mesh_replicating {
    for my $i (0 .. 2) {
        for my $db ($db1, $db2) {
            return 0 unless dbq($node_ports->[$i], $db,
                "SELECT count(*) FROM spock.sub_show_status()"
                . " WHERE status <> 'replicating'") eq '0';
            return 0 unless dbq($node_ports->[$i], $db,
                "SELECT count(*) FROM spock.sub_show_status()") eq '2';
        }
    }
    return 1;
}
ok(wait_for(90, \&mesh_replicating),
   'every subscription of the mesh is replicating, in both databases')
    or do {
        for my $i (0 .. 2) {
            for my $db ($db1, $db2) {
                diag("n" . ($i + 1) . " $db: " . dbq($node_ports->[$i], $db,
                    "SELECT string_agg(subscription_name || '=' || status, ', ')"
                    . " FROM spock.sub_show_status()"));
            }
        }
    };
ok(wait_zero_lag(90), 'replication drained before the join');

# ---- the new node
my $n4_port    = $node_ports->[2] + 1;
my $n4_datadir = '/tmp/tmp_spock_node_3_datadir_bidir_multidb_peers';
track_datadir($n4_datadir);
my $manifest   = "$n4_datadir/spock_bidirectional_manifest.json";
my $n4_dsn     = "host=$host port=$n4_port dbname=$db1"
               . " user=$db_user password=$db_password";
my $n1_dsn     = "host=$host port=$node_ports->[0] dbname=$db1"
               . " user=$db_user password=$db_password";

my $n4_conf = '/tmp/tmp_spock_node_3_postgresql.conf.override.multidb_peers';
open my $conf_fh, '>', $n4_conf or die "Cannot write $n4_conf: $!";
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
print $conf_fh "spock.exception_behaviour=transdiscard\n";
print $conf_fh "spock.conflict_resolution=last_update_wins\n";
print $conf_fh "track_commit_timestamp=on\n";
print $conf_fh "port=$n4_port\n";
print $conf_fh "listen_addresses='*'\n";
print $conf_fh "logging_collector=on\n";
print $conf_fh "log_directory='$log_dir'\n";
print $conf_fh "log_filename='00${n4_port}.log'\n";
close $conf_fh;

remove_tree($n4_datadir) if -d $n4_datadir;

my @join = ($SCS_BIN, '--bidirectional',
            '--pgdata',          $n4_datadir,
            '--subscriber-name', 'n4',
            '--provider-dsn',    $n1_dsn,
            '--subscriber-dsn',  $n4_dsn,
            '--postgresql-conf', $n4_conf,
            '--databases',       "$db1,$db2");
# Leave the nodes one free worker slot: the join needs one for each database
# for its reverse subscriptions, so it is refused up front, where it used to
# leave the subscriptions down and the join waiting.  The number the nodes use
# depends on the PostgreSQL version, so it is counted, as the utility counts
# it, and not taken from a default.
my $in_use = 0;
for my $i (0 .. 2) {
    my $n = dbq($node_ports->[$i], 'postgres',
        "SELECT count(*) FROM pg_stat_activity WHERE backend_type NOT IN ("
        . "'client backend', 'autovacuum worker', 'autovacuum launcher',"
        . " 'walsender', 'walreceiver', 'walsummarizer', 'archiver',"
        . " 'checkpointer', 'background writer', 'walwriter', 'startup',"
        . " 'standalone backend', 'io worker', 'slotsync worker')");
    $in_use = $n if $n > $in_use;
}
for my $i (0 .. 2) {
    system_or_bail "$pg_bin/psql", '-X', '-p', $node_ports->[$i], '-d', 'postgres',
        '-c', "ALTER SYSTEM SET max_worker_processes = " . ($in_use + 1);
    system_or_bail "$pg_bin/pg_ctl", 'restart', '-w', '-D',
        $config->{node_datadirs}->[$i], '-m', 'fast',
        '-l', "$log_dir/n" . ($i + 1) . "_multidb_peers_tight_restart.log";
    ok(wait_for_pg_ready($host, $node_ports->[$i], $pg_bin, 30),
       'n' . ($i + 1) . " restarted with one free worker slot (limit " . ($in_use + 1) . ")")
        or BAIL_OUT('cannot continue without the node');
}
ok(wait_for(90, \&mesh_replicating),
   'the mesh is replicating again with one free worker slot');
ok(wait_zero_lag(90), 'replication drained with one free worker slot');
{
    my $out = `@{[ join(' ', map { "'$_'" } @join) ]} 2>&1`;
    isnt($?, 0, 'the join is refused when the existing nodes have no free worker slot');
    like($out, qr/has 1 free background worker slot\(s\) but the join needs 2/,
         'the refusal counts the worker slots');
    is(dbq($node_ports->[0], 'postgres',
           "SELECT count(*) FROM pg_replication_slots WHERE slot_name LIKE 'spk_%n4%'"),
       '0', 'no slot was created for the refused join');
    ok(!-e $n4_datadir, 'the refused join left no data directory');
}

# Raise the limit, as the refusal says.
for my $i (0 .. 2) {
    system_or_bail "$pg_bin/psql", '-X', '-p', $node_ports->[$i], '-d', 'postgres',
        '-c', "ALTER SYSTEM SET max_worker_processes = 20";
    system_or_bail "$pg_bin/pg_ctl", 'restart', '-w', '-D',
        $config->{node_datadirs}->[$i], '-m', 'fast',
        '-l', "$log_dir/n" . ($i + 1) . "_multidb_peers_restart.log";
    ok(wait_for_pg_ready($host, $node_ports->[$i], $pg_bin, 30),
       'n' . ($i + 1) . ' restarted with more worker processes')
        or BAIL_OUT('cannot continue without the node');
}

ok(wait_zero_lag(120), 'replication drained after the restarts');

# The new node's own limit is checked as well: two databases with three peers
# each need an apply worker per subscription, a manager per database, the
# supervisor, the launcher and, before PostgreSQL 18, the failover slot worker.
{
    # the existing nodes' postgresql.auto.conf now holds the raised limit, so
    # the new node's own value has to come from --postgresql-auto-conf
    my $small = "$n4_conf.small_auto";
    open my $o, '>', $small or die $!;
    print $o "max_worker_processes = 8\n";
    close $o;
    my @cmd = (@join, '--postgresql-auto-conf', $small);
    my $out = `@{[ join(' ', map { "'$_'" } @cmd) ]} 2>&1`;
    isnt($?, 0, 'a new node with too few worker processes is refused');
    like($out, qr/the new node would get max_worker_processes = 8 but needs 1[01]\b/,
         'the refusal names the setting and the count');
    ok(!-e $n4_datadir, 'the refused join left no data directory');
}

# The output goes to a file: the new node's postmaster inherits the utility's
# stdout, so a pipe would not reach end of file until n4 is stopped.
my $join_log = "$log_dir/089_join.log";
unlink($join_log);
system(join(' ', map { "'$_'" } @join) . " > '$join_log' 2>&1");
my $join_rc = $?;
is($join_rc, 0, 'the two-database join with two peers per database succeeds')
    or do {
        open my $lf, '<', $join_log;
        local $/;
        my $o = <$lf>;
        BAIL_OUT("the join failed:\n$o");
    };
ok(wait_for_pg_ready($host, $n4_port, $pg_bin, 60), 'n4 is running');

{
    open my $fh, '<', $manifest or die "Cannot read $manifest: $!";
    local $/;
    my $m = <$fh>;
    close $fh;
    ok($m =~ /"status":\s*"complete"/, 'the manifest is complete');
    my @stages = $m =~ /"stage":\s*"([^"]+)"/g;
    is_deeply(\@stages, ['verified', 'verified'],
              'both databases are recorded as verified');
    my @peers = $m =~ /"node_name":\s*"(n[0-9])"/g;
    is(scalar(@peers), 4, 'the manifest records two peers in each database')
        or diag("peer entries: @peers");
}

is(dbq($n4_port, 'postgres', "SHOW spock.readonly"), 'off',
   'read-only mode was lifted');
is(dbq($n4_port, 'postgres', "SHOW spock.exception_behaviour"), 'transdiscard',
   'the configured exception behaviour is back');

for my $db ($db1, $db2) {
    is(dbq($n4_port, $db, "SELECT node_name FROM spock.node_info()"), 'n4',
       "n4 is a spock node named n4 in $db");
    is(dbq($n4_port, $db,
           "SELECT count(*) FROM spock.subscription WHERE sub_enabled"), '3',
       "n4 subscribes to all three existing nodes in $db");
    for my $i (0 .. 2) {
        is(dbq($node_ports->[$i], $db,
               "SELECT count(*) FROM spock.subscription"
               . " WHERE sub_name LIKE '%n4' AND sub_enabled"),
           '1', 'n' . ($i + 1) . " subscribes to n4 in $db");
    }
}
is(dbq($n4_port, $db1, "SELECT count(*) FROM t_one"), '100', 'n4 has the seed rows in the first database');
is(dbq($n4_port, $db2, "SELECT count(*) FROM t_two"), '100', 'n4 has the seed rows in the second database');

# data written on n4 reaches every node, and data written on each of the
# other nodes reaches n4, in both databases
for my $case ([$db1, 't_one', 1000], [$db2, 't_two', 2000]) {
    my ($db, $tbl, $base) = @$case;
    system_or_bail "$pg_bin/psql", '-X', '-p', $n4_port, '-d', $db, '-c',
        "INSERT INTO $tbl VALUES ($base + 1, 'from n4')";
    for my $i (0 .. 2) {
        system_or_bail "$pg_bin/psql", '-X', '-p', $node_ports->[$i], '-d', $db, '-c',
            "INSERT INTO $tbl VALUES ($base + " . ($i + 2) . ", 'from n" . ($i + 1) . "')";
    }
    my @ports = (@$node_ports, $n4_port);
    for my $port (@ports) {
        ok(wait_for(90, sub {
               dbq($port, $db, "SELECT count(*) FROM $tbl WHERE id > $base") eq '4' }),
           "all four rows of $tbl reached the node on port $port in $db");
    }
}

system_or_bail "$pg_bin/pg_ctl", 'stop', '-w', '-D', $n4_datadir, '-m', 'fast';
remove_tree($n4_datadir);
destroy_cluster('Cleanup');
done_testing();
