use strict;
use warnings;
use Test::More;
use lib '.';
use SpockTest qw(
    create_cluster destroy_cluster
    get_test_config scalar_query psql_or_bail
    wait_for_sub_status wait_for_exception_log
    poll_query_until sync_nodes
);

# DROP OWNED is not sent by automatic DDL replication, DROP ROLE is.
#
# 1. DROP OWNED and DROP ROLE on n1 only: n2 keeps the table, and its apply
#    worker fails on the DROP ROLE, which disables the subscription.
# 2. DROP OWNED on n2 and enabling the subscription lets the DROP ROLE
#    through, and replication goes on.
# 3. The documented order, DROP OWNED on each node and then DROP ROLE, works
#    without an error.
# 4. With transdiscard on n2, the failed DROP ROLE is skipped and the role
#    stays there, until it is dropped on n2 alone.

create_cluster(2, 'Create 2-node cluster');

my $config      = get_test_config();
my $node_ports  = $config->{node_ports};
my $host        = $config->{host};
my $dbname      = $config->{db_name};
my $db_user     = $config->{db_user};
my $db_password = $config->{db_password};
my $pg_bin      = $config->{pg_bin};

my $p1 = $node_ports->[0];
my $conn_n1 = "host=$host dbname=$dbname port=$p1 user=$db_user password=$db_password";

# Output of a statement on n1, with its notices and warnings.
sub n1_output
{
    my ($sql) = @_;
    return `$pg_bin/psql -X -p $p1 -d $dbname -c "$sql" 2>&1`;
}

sub role_count
{
    my ($node, $role) = @_;
    return scalar_query($node,
        "SELECT count(*) FROM pg_roles WHERE rolname = '$role'");
}

sub table_count
{
    my ($node, $table) = @_;
    return scalar_query($node,
        "SELECT count(*) FROM pg_class WHERE relname = '$table'");
}

psql_or_bail(2,
    "SELECT spock.sub_create('sub_n1_n2', '$conn_n1', " .
    "ARRAY['default', 'default_insert_only', 'ddl_sql'], false, false)");
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 30),
    'subscription is replicating');

# A role, its table and a table to see that replication goes on, all made
# on n1 and sent to n2.
psql_or_bail(1, "CREATE ROLE owned_r1");
psql_or_bail(1, "CREATE TABLE owned_t1 (id int PRIMARY KEY, v text)");
psql_or_bail(1, "ALTER TABLE owned_t1 OWNER TO owned_r1");
psql_or_bail(1, "CREATE TABLE marker (id int PRIMARY KEY)");
psql_or_bail(1, "INSERT INTO owned_t1 VALUES (1, 'one')");
ok(sync_nodes(1, 2), 'n2 has applied the setup');

is(scalar_query(2,
        "SELECT pg_get_userbyid(relowner) FROM pg_class " .
        "WHERE relname = 'owned_t1'"),
    'owned_r1', 'n2 has the table of the role');
is(scalar_query(2, "SELECT count(*) FROM owned_t1"), '1',
    'n2 has the row');
is(scalar_query(1,
        "SELECT count(*) FROM spock.tables WHERE relname = 'owned_t1' " .
        "AND set_name IS NOT NULL"),
    '1', 'the table is in a replication set on n1');

# 1. DROP OWNED and DROP ROLE on n1 only.
my $out = n1_output("DROP OWNED BY owned_r1");
like($out, qr/WARNING:\s+DROP OWNED is not replicated/,
    'DROP OWNED warns that it is not replicated');
like($out, qr/Run it on every node before DROP ROLE/,
    'the warning tells what to do');
is(table_count(1, 'owned_t1'), '0', 'n1 dropped the table');
is(scalar_query(1,
        "SELECT count(*) FROM spock.tables WHERE relname = 'owned_t1'"),
    '0', 'n1 dropped its replication set membership');

psql_or_bail(1, "DROP ROLE owned_r1");

ok(wait_for_sub_status(2, 'sub_n1_n2', 'disabled', 60),
    'the DROP ROLE disables the subscription on n2');
ok(wait_for_exception_log(2,
        "error_message LIKE '%owned_r1%cannot be dropped%'", 30),
    'the exception log has the failed DROP ROLE');
is(table_count(2, 'owned_t1'), '1', 'n2 still has the table');
is(scalar_query(2, "SELECT count(*) FROM owned_t1"), '1',
    'n2 still has the row');
is(role_count(2, 'owned_r1'), '1', 'n2 still has the role');

# 2. DROP OWNED on n2, and go on.
psql_or_bail(2, "DROP OWNED BY owned_r1");
psql_or_bail(2, "SELECT spock.sub_enable('sub_n1_n2')");
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 60),
    'the subscription is replicating again');
ok(poll_query_until(2,
        "SELECT count(*) FROM pg_roles WHERE rolname = 'owned_r1'", '0', 60),
    'n2 applied the DROP ROLE');

psql_or_bail(1, "INSERT INTO marker VALUES (1)");
ok(sync_nodes(1, 2), 'n2 has caught up');
is(scalar_query(2, "SELECT count(*) FROM marker"), '1',
    'a later change reaches n2');

# 3. The documented order.
psql_or_bail(1, "CREATE ROLE owned_r2");
psql_or_bail(1, "CREATE TABLE owned_t2 (id int PRIMARY KEY)");
psql_or_bail(1, "ALTER TABLE owned_t2 OWNER TO owned_r2");
ok(sync_nodes(1, 2), 'n2 has the second role and its table');
is(table_count(2, 'owned_t2'), '1', 'n2 has the second table');

my $exceptions = scalar_query(2, "SELECT count(*) FROM spock.exception_log");

psql_or_bail(1, "DROP OWNED BY owned_r2");
psql_or_bail(2, "DROP OWNED BY owned_r2");
psql_or_bail(1, "DROP ROLE owned_r2");
ok(sync_nodes(1, 2), 'n2 has applied the DROP ROLE');

is(role_count(2, 'owned_r2'), '0', 'the role is gone on n2');
is(table_count(2, 'owned_t2'), '0', 'the table is gone on n2');
is(scalar_query(2, "SELECT count(*) FROM spock.exception_log"), $exceptions,
    'no new exception on n2');
is(scalar_query(2,
        "SELECT status FROM spock.sub_show_status() " .
        "WHERE subscription_name = 'sub_n1_n2'"),
    'replicating', 'the subscription stayed up');

# 4. transdiscard: the DROP ROLE is skipped on n2, and replication goes on.
psql_or_bail(2, "ALTER SYSTEM SET spock.exception_behaviour = 'transdiscard'");
psql_or_bail(2, "SELECT pg_reload_conf()");
ok(poll_query_until(2,
        "SELECT current_setting('spock.exception_behaviour')",
        'transdiscard', 30),
    'n2 runs with transdiscard');

psql_or_bail(1, "CREATE ROLE owned_r3");
psql_or_bail(1, "CREATE TABLE owned_t3 (id int PRIMARY KEY)");
psql_or_bail(1, "ALTER TABLE owned_t3 OWNER TO owned_r3");
ok(sync_nodes(1, 2), 'n2 has the third role and its table');

psql_or_bail(1, "DROP OWNED BY owned_r3");
psql_or_bail(1, "DROP ROLE owned_r3");
ok(wait_for_exception_log(2,
        "error_message LIKE '%owned_r3%cannot be dropped%'", 30),
    'the exception log has the skipped DROP ROLE');
psql_or_bail(1, "INSERT INTO marker VALUES (2)");
ok(sync_nodes(1, 2), 'n2 went on past the DROP ROLE');
is(scalar_query(2, "SELECT count(*) FROM marker"), '2',
    'a later change reaches n2');
is(scalar_query(2,
        "SELECT status FROM spock.sub_show_status() " .
        "WHERE subscription_name = 'sub_n1_n2'"),
    'replicating', 'the subscription is not disabled');
is(role_count(2, 'owned_r3'), '1', 'the role is still on n2');
is(table_count(2, 'owned_t3'), '1', 'and so is its table');

# Dropped on n2 alone, with automatic DDL replication off in the session.
# The table is in a replication set, so DROP OWNED needs CASCADE then.
psql_or_bail(2,
    "SET spock.enable_ddl_replication = off; " .
    "DROP OWNED BY owned_r3 CASCADE; DROP ROLE owned_r3");
is(role_count(2, 'owned_r3'), '0', 'the role is gone on n2');
is(table_count(2, 'owned_t3'), '0', 'the table is gone on n2');

psql_or_bail(2, "SELECT spock.sub_drop('sub_n1_n2')");

destroy_cluster('Destroy cluster');

done_testing();
