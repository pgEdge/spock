use strict;
use warnings;
use Test::More;
use File::Path qw(remove_tree);
use lib '.';
use SpockTest qw(create_cluster cross_wire destroy_cluster system_or_bail
                 system_maybe get_test_config scalar_query);

# =============================================================================
# --bidirectional refuses a cluster it cannot join the same way in every
# database, before it creates anything:
#
#   - a peer that is reached at a database of another name than the source's
#     (the join derives the peer's slot names from the source's name);
#   - databases that do not have the same peers.
#
# Three nodes (n1, n2, n3) are fully meshed in the first database; the second
# database exists on n1 and n2 only.  A fourth node, n4, tries to join.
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

cross_wire(3, ['n1', 'n2', 'n3'], 'Cross-wire n1, n2 and n3 in the first database');

sub dbq {
    my ($port, $db, $sql) = @_;
    open(my $fh, '-|', "$pg_bin/psql", '-X', '-t', '-A', '-p', $port,
         '-d', $db, '-c', $sql) or die "cannot run psql: $!";
    local $/;
    my $out = <$fh>;
    close($fh) or die "psql failed on port $port: $sql";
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

# ---- the second database, on n1 and n2 only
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
   'the second database is wired between n1 and n2');

my $n1_dsn = "host=$host port=$node_ports->[0] dbname=$db1"
           . " user=$db_user password=$db_password";
my $n4_port    = $node_ports->[2] + 1;
my $n4_datadir = '/tmp/tmp_spock_node_3_datadir_bidir_multidb_refusals';
my $n4_pending = "${n4_datadir}.spock_bidir_pending.json";

sub n4_args {
    my ($dbs) = @_;
    return ($SCS_BIN, '--bidirectional',
            '--pgdata',          $n4_datadir,
            '--subscriber-name', 'n4',
            '--provider-dsn',    $n1_dsn,
            '--subscriber-dsn',  "host=$host port=$n4_port dbname=$db1"
                                 . " user=$db_user password=$db_password",
            '--databases',       $dbs);
}

sub run_capture {
    my (@cmd) = @_;
    open(my $fh, '-|', join(' ', map { "'$_'" } @cmd) . ' 2>&1')
        or die "cannot run @cmd: $!";
    local $/;
    my $out = <$fh>;
    close $fh;
    return ($? >> 8, $out // '');
}

sub slots_for_n4 {
    my $c = 0;
    for my $i (0 .. 2) {
        $c += dbq($node_ports->[$i], 'postgres',
                  "SELECT count(*) FROM pg_replication_slots WHERE slot_name LIKE 'spk_%n4%'");
    }
    return $c;
}

sub nothing_created {
    my ($what) = @_;
    is(slots_for_n4(), 0, "no slot was created ($what)");
    ok(!-e $n4_datadir && !-e $n4_pending,
       "no data directory or sidecar was left ($what)");
}

# =============================================================================
# TEST: a peer reached at another database name than the source's.
# n1 is told that n2's database is called "postgres".
# =============================================================================
remove_tree($n4_datadir) if -d $n4_datadir;
unlink($n4_pending) if -f $n4_pending;
my $n2_iface = "(SELECT node_id FROM spock.node WHERE node_name = 'n2')";
system_or_bail "$pg_bin/psql", '-X', '-p', $node_ports->[0], '-d', $db1, '-c',
    "UPDATE spock.node_interface SET if_dsn = "
    . "regexp_replace(if_dsn, 'dbname=[^ ]+', 'dbname=postgres') "
    . "WHERE if_nodeid = $n2_iface";
my ($rc, $out) = run_capture(n4_args($db1));
isnt($rc, 0, 'a peer under another database name is refused');
like($out, qr/peer "n2" is reached at database "postgres", not "\Q$db1\E" as on the source/,
     'the refusal names the peer and both database names');
nothing_created('another database name');
system_or_bail "$pg_bin/psql", '-X', '-p', $node_ports->[0], '-d', $db1, '-c',
    "UPDATE spock.node_interface SET if_dsn = "
    . "regexp_replace(if_dsn, 'dbname=[^ ]+', 'dbname=$db1') "
    . "WHERE if_nodeid = $n2_iface";

# =============================================================================
# TEST: a peer whose recorded DSN names no database.  The utility asks the peer
# which database the DSN reaches, rather than taking the missing name for a
# mismatch.  libpq takes the default from PGDATABASE, so the answer is the
# source's database in the first run and another one in the second.
# =============================================================================
system_or_bail "$pg_bin/psql", '-X', '-p', $node_ports->[0], '-d', $db1, '-c',
    "UPDATE spock.node_interface SET if_dsn = "
    . "regexp_replace(if_dsn, ' ?dbname=[^ ]+', '') "
    . "WHERE if_nodeid = $n2_iface";
is(dbq($node_ports->[0], $db1,
       "SELECT count(*) FROM spock.node_interface WHERE if_dsn LIKE '%dbname=%' "
       . "AND if_nodeid = $n2_iface"), '0',
   "n1 records a DSN without a database for n2");

{
    local $ENV{PGDATABASE} = 'postgres';
    ($rc, $out) = run_capture(n4_args($db1));
    isnt($rc, 0, 'a DSN that reaches another database by default is refused');
    like($out, qr/peer "n2" is reached at database "postgres", not "\Q$db1\E" as on the source/,
         'the refusal names the database the peer answered with');
    nothing_created('a DSN that reaches another database by default');
}

{
    local $ENV{PGDATABASE} = $db1;
    ($rc, $out) = run_capture(n4_args("$db1,$db2"));
    isnt($rc, 0, 'the run goes on past the database check and stops at the peers check');
    unlike($out, qr/is reached at database/,
           'a DSN that reaches the source\'s database by default is not refused as a mismatch');
    like($out, qr/needs the same peers in every database/,
         'the join is refused later, for the different peers');
    nothing_created('a DSN without a database');
}

system_or_bail "$pg_bin/psql", '-X', '-p', $node_ports->[0], '-d', $db1, '-c',
    "UPDATE spock.node_interface SET if_dsn = "
    . "if_dsn || ' dbname=$db1' WHERE if_nodeid = $n2_iface";

# =============================================================================
# TEST: databases with different peers.  The first database has n2 and n3 as
# peers of n1, the second has n2 only.
# =============================================================================
($rc, $out) = run_capture(n4_args("$db1,$db2"));
isnt($rc, 0, 'databases with different peers are refused');
like($out, qr/database "\Q$db1\E" has the peers "n2", "n3" but database "\Q$db2\E" has the peers "n2"; --bidirectional needs the same peers in every database/,
     'the refusal names both databases and their peers');
nothing_created('different peers');

# The same databases in the other order are refused as well.
($rc, $out) = run_capture(n4_args("$db2,$db1"));
isnt($rc, 0, 'the order of --databases does not matter');
like($out, qr/needs the same peers in every database/,
     'the refusal is the same in the other order');
nothing_created('different peers, other order');

# =============================================================================
# TEST: databases whose names give the same replication slot name.  Spock
# turns every character outside [a-z0-9_] into an underscore, so "mdb-a" and
# "mdb_a" collide.  Both are wired between n1 and n2, so they have the same
# peers and only the slot names tell them apart.
# =============================================================================
my @twins = ('mdb-a', 'mdb_a');
for my $db (@twins) {
    for my $i (0, 1) {
        my $p = $node_ports->[$i];
        my $n = 'n' . ($i + 1);
        system_or_bail "$pg_bin/psql", '-X', '-p', $p, '-d', 'postgres', '-c',
            "CREATE DATABASE \"$db\"";
        system_or_bail "$pg_bin/psql", '-X', '-p', $p, '-d', $db, '-c',
            "CREATE EXTENSION spock";
        system_or_bail "$pg_bin/psql", '-X', '-p', $p, '-d', $db, '-c',
            "SELECT spock.node_create('$n', 'host=$host dbname=$db port=$p "
            . "user=$db_user password=$db_password')";
    }
    for my $i (0, 1) {
        my $j = 1 - $i;
        my ($src, $dst) = ('n' . ($i + 1), 'n' . ($j + 1));
        system_or_bail "$pg_bin/psql", '-X', '-p', $node_ports->[$i], '-d', $db, '-c',
            "SELECT spock.sub_create('sub_${src}_${dst}', 'host=$host dbname=$db "
            . "port=$node_ports->[$j] user=$db_user password=$db_password', "
            . "ARRAY['default', 'default_insert_only', 'ddl_sql'], false, false)";
    }
}
ok(wait_for(60, sub {
       dbq($node_ports->[0], $twins[0],
           "SELECT count(*) FROM spock.subscription WHERE sub_enabled") eq '1'
    && dbq($node_ports->[0], $twins[1],
           "SELECT count(*) FROM spock.subscription WHERE sub_enabled") eq '1' }),
   'the two databases with colliding names are wired between n1 and n2');

($rc, $out) = run_capture(n4_args(join(',', @twins)));
isnt($rc, 0, 'databases with the same generated slot name are refused');
like($out, qr/databases "mdb-a" and "mdb_a" would use the same replication slot name "[^"]+" on the source/,
     'the refusal names both databases and the slot name');
nothing_created('the same generated slot name');

remove_tree($n4_datadir) if -d $n4_datadir;
unlink($n4_pending) if -f $n4_pending;
destroy_cluster('Cleanup');
done_testing();
