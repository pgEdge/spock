use strict;
use warnings;
use POSIX ();
use Test::More;
use lib '.';
use SpockTest qw(
    create_cluster destroy_cluster
    system_maybe get_test_config psql_or_bail
    wait_for_sub_status
);

# =============================================================================
# Test 133: apply workers of different databases that share a subscription
#           name must not share an exception-log entry
# =============================================================================
# Every database of a node has its own apply worker and its own replication
# slot, and operators commonly name the subscription the same in each
# (sub_n1_n2).  Replication is unaffected, but the per-worker entry in the
# shared SpockExceptionLog array is looked up by subscription name only, so
# the workers cannot tell their entries apart and use the same one.  The entry
# holds local_tuple, a HeapTuple pointer into the heap of whichever process
# stored it.
#
# Interleaving driven here with an injection point:
#   1. worker A (db1) replays a transaction whose UPDATE finds no row, takes the
#      subtransaction ERROR, and parks right before it reads local_tuple to
#      build its spock.exception_log entry;
#   2. worker B (db2) applies an ordinary UPDATE, storing a pointer to its own
#      tuple copy in the shared entry;
#   3. A resumes and dereferences B's pointer.
# Expected: A logs the missing row with no local tuple.  Before the fix: A reads
# a pointer that is meaningless in its address space (segfault, or a bogus
# local tuple in the log).
# =============================================================================

my $POINT = 'spock-apply-exception-log-before-local-tuple';

# The injection point exists only in PG 17+ servers built with injection points
# support, and the injection_points module has to be installed.
{
    my $pre       = get_test_config();
    my $pg_bin    = $pre->{pg_bin};
    my $pkglibdir = `"$pg_bin/pg_config" --pkglibdir`;
    my $sharedir  = `"$pg_bin/pg_config" --sharedir`;
    chomp($pkglibdir, $sharedir);

    plan skip_all => 'server built without injection points'
        unless -e "$pkglibdir/injection_points.so"
            || -e "$pkglibdir/injection_points.dylib";
    plan skip_all => 'injection_points extension not available'
        unless -f "$sharedir/extension/injection_points.control";
}

create_cluster(2, 'Create 2-node cluster for shared exception-log entry test');

my $config  = get_test_config();
my $host    = $config->{host};
my $db1     = $config->{db_name};
my $db2     = 'regression2';
my $db_user = $config->{db_user};
my $db_pw   = $config->{db_password};
my $pg_bin  = $config->{pg_bin};
my ($p1, $p2) = @{ $config->{node_ports} };
my $log_n2  = "$config->{log_dir}/00${p2}.log";

# Run SQL against one database of one node, return trimmed output ('' on error).
sub dbq
{
    my ($port, $db, $sql) = @_;
    open(my $ph, '-|', "$pg_bin/psql", '-X', '-A', '-t', '-p', $port,
         '-d', $db, '-c', $sql) or die "psql: $!";
    local $/;
    my $out = <$ph> // '';
    close($ph);
    $out =~ s/^\s+|\s+$//g;
    return $out;
}

# Like dbq, but die if psql fails.  For setup, where a failure would otherwise
# only show up later as an unrelated check.
sub dbq_ok
{
    my ($port, $db, $sql) = @_;
    open(my $ph, '-|', "$pg_bin/psql", '-X', '-A', '-t',
         '-v', 'ON_ERROR_STOP=1', '-p', $port, '-d', $db, '-c', $sql)
        or die "psql: $!";
    local $/;
    my $out = <$ph> // '';
    close($ph) or die "psql failed on port $port, database $db: $sql";
    $out =~ s/^\s+|\s+$//g;
    return $out;
}

sub poll
{
    my ($port, $db, $sql, $expected, $secs) = @_;
    for (1 .. $secs * 2)
    {
        return 1 if dbq($port, $db, $sql) eq $expected;
        select(undef, undef, undef, 0.5);
    }
    return 0;
}

# Second database on both nodes, with its own spock node.
for my $n (1, 2)
{
    psql_or_bail($n, "CREATE DATABASE $db2");
}
for my $p ($p1, $p2)
{
    dbq_ok($p, $db2, "CREATE EXTENSION spock");
}
dbq_ok($p1, $db2, "SELECT spock.node_create('n1', 'host=$host dbname=$db2 " .
             "port=$p1 user=$db_user password=$db_pw')");
dbq_ok($p2, $db2, "SELECT spock.node_create('n2', 'host=$host dbname=$db2 " .
             "port=$p2 user=$db_user password=$db_pw')");

psql_or_bail(2, "ALTER SYSTEM SET spock.exception_behaviour = transdiscard");
psql_or_bail(2, "SELECT pg_reload_conf()");

# Same table in both databases on both nodes.
for my $db ($db1, $db2)
{
    dbq_ok($p1, $db, "SET spock.enable_ddl_replication = off; " .
                "CREATE TABLE vt (id int PRIMARY KEY, v text); " .
                "SELECT spock.repset_add_table('default', 'vt')");
    dbq_ok($p2, $db, "CREATE TABLE vt (id int PRIMARY KEY, v text)");
}

# Same subscription name in both databases of n2 (each has its own
# replication slot, named after the database).
for my $db ($db1, $db2)
{
    my $prov = "host=$host dbname=$db port=$p1 user=$db_user password=$db_pw";
    dbq_ok($p2, $db, "SELECT spock.sub_create('sub_n1_n2', '$prov', " .
                "ARRAY['default','default_insert_only'], false, false)");
    ok(poll($p2, $db, "SELECT status FROM spock.sub_show_status() " .
                      "WHERE subscription_name = 'sub_n1_n2'",
            'replicating', 30),
        "sub_n1_n2 replicating in $db");
}

for my $db ($db1, $db2)
{
    dbq_ok($p1, $db, "INSERT INTO vt SELECT g, 'seed' FROM generate_series(1,3) g");
    ok(poll($p2, $db, "SELECT count(*) FROM vt", '3', 30),
        "seed rows replicated in $db");
}

# injection_points lives in db1 of n2 (attachments are cluster-wide).
dbq_ok($p2, $db1, "CREATE EXTENSION injection_points");

# Make row 1 missing on n2/db1 so the next UPDATE on n1/db1 finds nothing.
dbq_ok($p2, $db1, "DELETE FROM vt WHERE id = 1");
dbq_ok($p2, $db1, "TRUNCATE spock.exception_log");

my $off = -s $log_n2 // 0;

dbq_ok($p2, $db1, "SELECT injection_points_attach('$POINT', 'wait')");

# Step 1: worker A reaches the park point.
dbq_ok($p1, $db1, "UPDATE vt SET v = 'upd' WHERE id = 1");
ok(poll($p2, $db1, "SELECT count(*) FROM pg_stat_activity " .
                   "WHERE wait_event = '$POINT'", '1', 60),
    'worker A is parked after the subtransaction ERROR');

# Step 2: worker B applies an ordinary UPDATE and writes the shared entry.
dbq_ok($p1, $db2, "UPDATE vt SET v = 'b' WHERE id = 2");
ok(poll($p2, $db2, "SELECT v FROM vt WHERE id = 2", 'b', 30),
    'worker B applied its UPDATE while A was parked');

# Step 3: release A.
dbq_ok($p2, $db1, "SELECT injection_points_wakeup('$POINT')");
ok(poll($p2, $db1, "SELECT count(*) FROM pg_stat_activity " .
                   "WHERE wait_event = '$POINT'", '0', 30),
    'worker A left the park point');

# Not dbq_ok: if worker A crashed the server, this has to fail quietly so the
# checks below report it.
dbq($p2, $db1, "SELECT injection_points_detach('$POINT')");

# Give the server time to crash and recover, or to finish the exception.
ok(poll($p2, $db1, "SELECT count(*) FROM spock.exception_log " .
                   "WHERE table_name = 'vt'", '1', 90),
    'missing-row exception was logged exactly once');

my $log = '';
if (open(my $lf, '<', $log_n2))
{
    seek($lf, $off, 0);
    local $/;
    $log = <$lf> // '';
    close($lf);
}
unlike($log, qr/terminated by signal/,
    'worker A did not crash dereferencing another worker\'s tuple pointer');

is(dbq($p2, $db1, "SELECT count(*) FROM spock.exception_log " .
                "WHERE table_name = 'vt' AND local_tup IS NULL"),
    '1', 'missing-row exception was logged without a local tuple');

destroy_cluster('Destroy cluster after shared exception-log entry test');
done_testing();
