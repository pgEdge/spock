use strict;
use warnings;
use Test::More;
use lib '.';
use SpockTest qw(
    create_cluster destroy_cluster
    get_test_config psql_or_bail system_or_bail wait_for_pg_ready
    log_since log_offset
);

# =============================================================================
# Test 135: exception-log entries are given back when a subscription or its
#           database is dropped
# =============================================================================
# Every apply worker keeps one entry in the shared exception log, which has
# max_worker_processes entries.  The entry is claimed on the worker's first
# BEGIN and used to be kept until the server restarted, so a server that kept
# creating and dropping subscriptions, or databases holding subscriptions,
# eventually failed with "unable to find an empty exception log slot".
#
# Cycle through more subscriptions than the log has entries, once dropping each
# subscription with spock.sub_drop() and once dropping the database that holds
# it, and check that no worker ever finds the log full.
# =============================================================================

create_cluster(2, 'Create 2-node cluster for exception-log entry release test');

my $config  = get_test_config();
my $host    = $config->{host};
my $db1     = $config->{db_name};
my $db_user = $config->{db_user};
my $db_pw   = $config->{db_password};
my $pg_bin  = $config->{pg_bin};
my ($p1, $p2) = @{ $config->{node_ports} };
my $datadir2 = $config->{node_datadirs}->[1];
my $log_file = $config->{log_file};

# Fix the size of the exception log, which has max_worker_processes entries.
my $limit = 8;
open(my $conf, '>>', "$datadir2/postgresql.conf")
    or die "Cannot open $datadir2/postgresql.conf: $!";
print $conf "max_worker_processes = $limit\n";
close($conf);

system_or_bail("$pg_bin/pg_ctl", '-D', $datadir2, '-w', '-m', 'fast', 'stop');
system("$pg_bin/postgres -D $datadir2 >> '$log_file' 2>&1 &");
ok(wait_for_pg_ready($host, $p2, $pg_bin, 30),
    "n2 restarted with max_worker_processes = $limit");

my $log_start = log_offset(2);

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

# Like dbq, but die if psql fails.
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

my $prov = "host=$host dbname=$db1 port=$p1 user=$db_user password=$db_pw";

# One entry per apply worker, so this many subscriptions must not fit at once.
# DROP DATABASE leaves the replication origin of each dropped subscription
# behind, and the default limit on origins is 10: stay within it, counting the
# long-lived subscription below.
my $rounds = $limit + 1;
note("max_worker_processes = $limit, cycling $rounds subscriptions per case");

dbq_ok($p1, $db1, "SET spock.enable_ddl_replication = off; " .
                   "CREATE TABLE vt (id int PRIMARY KEY, v text); " .
                   "SELECT spock.repset_add_table('default', 'vt')");
dbq_ok($p2, $db1, "CREATE TABLE vt (id int PRIMARY KEY, v text)");

# The provider keeps a slot per subscription; remove the one of $sub once its
# walsender is gone, so the provider does not run out of slots.
sub drop_provider_slot
{
    my ($sub) = @_;
    my $where = "slot_name LIKE '%$sub' AND NOT active";

    poll($p1, $db1, "SELECT count(*) FROM pg_replication_slots " .
                    "WHERE slot_name LIKE '%$sub' AND active", '0', 30);
    dbq($p1, $db1, "SELECT pg_drop_replication_slot(slot_name) " .
                   "FROM pg_replication_slots WHERE $where");
}

# A subscription that outlives all the churn below, on its own table and
# replication set so that the temporary subscriptions do not receive its rows.
# Its entry must not be freed by the drops of other subscriptions and databases.
dbq_ok($p1, $db1, "SET spock.enable_ddl_replication = off; " .
                   "CREATE TABLE kt (id int PRIMARY KEY); " .
                   "SELECT spock.repset_create('keep'); " .
                   "SELECT spock.repset_add_table('keep', 'kt')");
dbq_ok($p2, $db1, "CREATE TABLE kt (id int PRIMARY KEY)");
dbq_ok($p2, $db1, "SELECT spock.sub_create('keepsub', '$prov', " .
                  "ARRAY['keep'], false, false)");
ok(poll($p2, $db1, "SELECT status FROM spock.sub_show_status() " .
                   "WHERE subscription_name = 'keepsub'", 'replicating', 30),
    'long-lived subscription is replicating');
dbq_ok($p1, $db1, "INSERT INTO kt VALUES (1)");
ok(poll($p2, $db1, "SELECT count(*) FROM kt WHERE id = 1", '1', 30),
    'long-lived subscription replicated a transaction before the churn');

my $next_id = 1;

# Case 1: the subscription is dropped, its database stays.
my $ok_sub = 1;
for my $i (1 .. $rounds)
{
    my $sub = "tmpsub_$i";
    my $id  = $next_id++;

    dbq_ok($p2, $db1, "SELECT spock.sub_create('$sub', '$prov', " .
                      "ARRAY['default'], false, false)");
    $ok_sub &&= poll($p2, $db1, "SELECT status FROM spock.sub_show_status() " .
                                "WHERE subscription_name = '$sub'",
                     'replicating', 30);
    dbq_ok($p1, $db1, "INSERT INTO vt VALUES ($id, 'sub')");
    $ok_sub &&= poll($p2, $db1, "SELECT count(*) FROM vt WHERE id = $id",
                     '1', 30);
    dbq_ok($p2, $db1, "SELECT spock.sub_drop('$sub')");
    drop_provider_slot($sub);
}
ok($ok_sub, "$rounds subscriptions each replicated a transaction after "
          . "their predecessors were dropped");

# Case 2: the database holding the subscription is dropped without dropping
# the subscription first.
my $ok_db = 1;
for my $i (1 .. $rounds)
{
    my $db  = "tmpdb_$i";
    my $sub = "tmpdbsub_$i";
    my $id  = $next_id++;

    dbq_ok($p2, 'postgres', "CREATE DATABASE $db");
    dbq_ok($p2, $db, "CREATE EXTENSION spock");
    dbq_ok($p2, $db, "SELECT spock.node_create('n2', 'host=$host " .
                     "dbname=$db port=$p2 user=$db_user password=$db_pw')");
    dbq_ok($p2, $db, "CREATE TABLE vt (id int PRIMARY KEY, v text)");
    dbq_ok($p2, $db, "SELECT spock.sub_create('$sub', '$prov', " .
                     "ARRAY['default'], false, false)");
    $ok_db &&= poll($p2, $db, "SELECT status FROM spock.sub_show_status() " .
                              "WHERE subscription_name = '$sub'",
                    'replicating', 30);
    dbq_ok($p1, $db1, "INSERT INTO vt VALUES ($id, 'db')");
    $ok_db &&= poll($p2, $db, "SELECT count(*) FROM vt WHERE id = $id",
                    '1', 30);
    dbq_ok($p2, 'postgres', "DROP DATABASE $db WITH (FORCE)");
    drop_provider_slot($sub);
}
ok($ok_db, "$rounds databases each replicated a transaction after "
         . "their predecessors were dropped");

dbq_ok($p1, $db1, "INSERT INTO kt VALUES (2)");
ok(poll($p2, $db1, "SELECT count(*) FROM kt WHERE id = 2", '1', 30),
    'long-lived subscription still replicates after the churn');
is(dbq($p2, $db1, "SELECT status FROM spock.sub_show_status() " .
                  "WHERE subscription_name = 'keepsub'"),
    'replicating', 'long-lived subscription is still replicating');

unlike(log_since(2, $log_start), qr/unable to find an empty exception log slot/,
    'no apply worker found the exception log full');

destroy_cluster('Destroy cluster after exception-log entry release test');
done_testing();
