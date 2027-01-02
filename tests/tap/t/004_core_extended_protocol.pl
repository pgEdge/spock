#!/usr/bin/env perl
#
# 004_core_extended_protocol.pl - statements sent over the extended query protocol
#
# tier: pr
#
# Drivers such as psycopg and JDBC send statements over the extended query
# protocol with bound parameters, where psql uses the simple protocol.  A
# CALL of a procedure that runs ROLLBACK or COMMIT over that protocol used
# to crash the backend: spock_ProcessUtility() passed pstmt to AutoDDL after
# the rest of the ProcessUtility chain had run, the procedure's ROLLBACK had
# released the portal's cached plan that owned pstmt, and AutoDDL read
# freed memory.  spock.wait_for_sync_event() does ROLLBACK in its wait loop,
# so any extended-protocol client could take a node down with it.
#
# The test sends its statements with pgbench -M extended, which binds each
# :variable as a parameter, and asserts that CALL with ROLLBACK and with
# COMMIT succeed, that the postmaster did not restart, and that DDL sent the
# same way still goes through AutoDDL.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster node_port pg_bin psql_or_bail
                 scalar_query scratch_dir);

create_cluster(1, 'single node');

my $port = node_port(1);
my $db   = 'regression';
my $dir  = scratch_dir('pgbench');

# Run a pgbench script once over the extended query protocol.  Returns
# pgbench's exit code and its combined output.
sub pgbench_script {
    my ($name, $script) = @_;
    my $file = "$dir/$name.sql";
    open(my $fh, '>', $file) or die "cannot write $file: $!";
    print $fh $script;
    close($fh);
    my $bin = pg_bin();
    my $out = `"$bin/pgbench" -n -t 1 -M extended -h 127.0.0.1 -p $port -f "$file" $db 2>&1`;
    return ($? >> 8, $out);
}

psql_or_bail(1, q{
    CREATE PROCEDURE p_rollback(n int) LANGUAGE plpgsql AS $$
    BEGIN
        FOR i IN 1..n LOOP ROLLBACK; END LOOP;
    END $$;
    CREATE PROCEDURE p_commit(n int) LANGUAGE plpgsql AS $$
    BEGIN
        FOR i IN 1..n LOOP COMMIT; END LOOP;
    END $$;
});

my $start_time = scalar_query(1, "SELECT extract(epoch FROM pg_postmaster_start_time())");

note('CALL with transaction control over the extended protocol');
my ($rc, $out) = pgbench_script('rollback', "\\set n 1\nCALL p_rollback(:n);\n");
is($rc, 0, 'CALL with ROLLBACK over the extended protocol succeeds') or diag($out);

($rc, $out) = pgbench_script('commit', "\\set n 3\nCALL p_commit(:n);\n");
is($rc, 0, 'CALL with COMMIT over the extended protocol succeeds') or diag($out);

is(scalar_query(1, "SELECT 'alive'"), 'alive', 'the server still answers');
is(scalar_query(1, "SELECT extract(epoch FROM pg_postmaster_start_time())"), $start_time,
   'the postmaster did not restart after a crash');

note('DDL over the extended protocol');
# The new table with a primary key lands in the default replication set, so
# AutoDDL still ran for it.
($rc, $out) = pgbench_script('ddl', "CREATE TABLE t_extended (id int PRIMARY KEY, v text);\n");
is($rc, 0, 'CREATE TABLE over the extended protocol succeeds') or diag($out);
is(scalar_query(1, "SELECT coalesce(string_agg(set_name, ','), '') FROM spock.tables " .
                   "WHERE relname = 't_extended' AND set_name IS NOT NULL"),
   'default', 'AutoDDL adds the table created over the extended protocol to the default replication set');

destroy_cluster('teardown');
done_testing();
