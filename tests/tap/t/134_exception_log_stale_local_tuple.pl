use strict;
use warnings;
use Test::More tests => 16;
use lib '.';
use SpockTest qw(
    create_cluster destroy_cluster
    get_test_config scalar_query psql_or_bail
    wait_for_sub_status wait_for_exception_log apply_worker_pid
    log_offset log_since
);

# =============================================================================
# Test 134: an exception logged for one operation must not take the local
#           tuple stored by an earlier operation of the same transaction
# =============================================================================
# The apply worker keeps the local tuple of the row an UPDATE or DELETE found
# in its shared exception-log entry.  An INSERT that fails before it stores or
# clears its own tuple, here while evaluating the default of a subscriber-only
# column, used to find the one left by the preceding UPDATE and log it as its
# own, or dereference it after its memory was released.
#
# One provider transaction runs an UPDATE that applies and an INSERT that
# fails, once for each exception_behaviour that applies the UPDATE.
# Expected: the INSERT's exception_log row has no local tuple.
# =============================================================================

create_cluster(2, 'Create 2-node cluster for stale local tuple test');

my $config  = get_test_config();
my $host    = $config->{host};
my $dbname  = $config->{db_name};
my $db_user = $config->{db_user};
my $db_pw   = $config->{db_password};
my ($p1)    = @{ $config->{node_ports} };

# The tables are created on each node separately.  On the subscriber, b has a
# column the provider does not have, whose default fails.
psql_or_bail(1, "SET spock.enable_ddl_replication = off; " .
                "CREATE TABLE a (id int PRIMARY KEY, v text); " .
                "CREATE TABLE b (id int PRIMARY KEY, v text); " .
                "INSERT INTO a SELECT g, 'orig' FROM generate_series(1,3) g; " .
                "SELECT spock.repset_add_table('default', 'a'); " .
                "SELECT spock.repset_add_table('default', 'b')");
psql_or_bail(2, "CREATE TABLE a (id int PRIMARY KEY, v text); " .
                "CREATE TABLE b (id int PRIMARY KEY, v text, " .
                "                c int DEFAULT (1/0)); " .
                "INSERT INTO a SELECT g, 'orig' FROM generate_series(1,3) g");

psql_or_bail(2, "ALTER SYSTEM SET spock.exception_logging = 'all'");
psql_or_bail(2, "SELECT spock.sub_create('sub_n1_n2', " .
                "'host=$host dbname=$dbname port=$p1 user=$db_user " .
                "password=$db_pw')");
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 60),
    'sub_n1_n2 replicating');

# A running apply worker adopts a reloaded setting only when its SIGHUP
# arrives.  Restart it instead: the postmaster handles the reload request
# before it learns that the worker exited, so the new worker starts with the
# new setting.
sub set_behaviour
{
    my ($behaviour) = @_;

    psql_or_bail(2, "ALTER SYSTEM SET spock.exception_behaviour = '$behaviour'");
    psql_or_bail(2, "SELECT pg_reload_conf()");

    my $old = apply_worker_pid(2, 'sub_n1_n2');
    psql_or_bail(2, "SELECT pg_terminate_backend($old)");

    my $new = '';
    for (1 .. 60)
    {
        $new = apply_worker_pid(2, 'sub_n1_n2', 1);
        last if $new ne '' && $new ne $old;
    }
    return $new ne '' && $new ne $old
        && wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 60);
}

my $row = 0;
for my $behaviour ('discard', 'transdiscard')
{
    $row++;
    ok(set_behaviour($behaviour),
        "$behaviour: apply worker restarted with the new setting");
    psql_or_bail(2, "TRUNCATE spock.exception_log");

    my $off = log_offset(2);

    psql_or_bail(1, "BEGIN; " .
                    "UPDATE a SET v = 'upd$row' WHERE id = $row; " .
                    "INSERT INTO b VALUES ($row, 'x'); " .
                    "COMMIT");

    ok(wait_for_exception_log(2, "table_name = 'b' AND operation = 'INSERT'", 60),
        "$behaviour: failed INSERT was logged");

    is(scalar_query(2, "SELECT count(*) FROM spock.exception_log " .
                       "WHERE table_name = 'b' AND local_tup IS NULL"),
       '1', "$behaviour: failed INSERT was logged without a local tuple");

    unlike(log_since(2, $off), qr/terminated by signal/,
        "$behaviour: apply worker did not crash");
}

is(scalar_query(2, "SELECT v FROM a WHERE id = 1"), 'upd1',
    'discard: the UPDATE before the failing INSERT was applied');

destroy_cluster('Destroy cluster after stale local tuple test');
