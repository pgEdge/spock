use strict;
use warnings;
use Test::More;
use lib '.';
use SpockTest qw(
    create_cluster destroy_cluster
    system_maybe
    get_test_config scalar_query psql_or_bail
    wait_for_sub_status
);

# =============================================================================
# Test 139: a decode-time fault during exception replay is discarded, not
#           crash-looped
# =============================================================================
# The provider's column is int8 and the subscriber's is int4, so the 8-byte
# internal-format datum cannot be decoded on the subscriber ("length 8 does
# not match the 4 bytes this type occupies").  That is a decode-time fault: it
# recurs identically on every replay, and replay-of-replay is fatal, so before
# the fix the worker crash-looped.
#
# The bad row shares a transaction with a good row on another table, so replay
# also exercises the success path of the decode subtransaction.  Under
# TRANSDISCARD the transaction must be discarded (logged as discarded, not
# counted as applied), the relcache reference must not be reported as leaked,
# and replication must carry on.
# =============================================================================

create_cluster(2, 'Create 2-node cluster for decode-time exception test');

my $config  = get_test_config();
my $p1      = $config->{node_ports}->[0];
my $p2      = $config->{node_ports}->[1];
my $conn_n1 = "host=$config->{host} dbname=$config->{db_name} port=$p1 " .
              "user=$config->{db_user} password=$config->{db_password}";
my $pg_log_n2 = "$config->{log_dir}/00${p2}.log";

open(my $fh, '>>', "$config->{node_datadirs}->[1]/postgresql.conf")
    or die "Cannot append to postgresql.conf: $!";
print $fh "spock.exception_behaviour=transdiscard\n";
close($fh);
psql_or_bail(2, "SELECT pg_reload_conf()");
sleep(2);

# Same name, different column type, DDL replication off so each node keeps its
# own definition.  t_ok has identical schema on both nodes.
psql_or_bail(1,
    "SET spock.enable_ddl_replication = off; " .
    "CREATE TABLE t_bad (id int PRIMARY KEY, v int8); " .
    "CREATE TABLE t_ok (id int PRIMARY KEY, v text); " .
    "SELECT spock.repset_add_table('default', 't_bad'); " .
    "SELECT spock.repset_add_table('default', 't_ok')");
psql_or_bail(2,
    "CREATE TABLE t_bad (id int PRIMARY KEY, v int4); " .
    "CREATE TABLE t_ok (id int PRIMARY KEY, v text)");

psql_or_bail(2,
    "SELECT spock.sub_create('sub_n1_n2', '$conn_n1', " .
    "ARRAY['default', 'default_insert_only'], false, false)");
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 30),
    'sub_n1_n2 reaches replicating state');

sub wait_for {
    my ($sql, $want) = @_;
    for (1 .. 30) {
        my $v = scalar_query(2, $sql);
        return 1 if defined $v && $v eq $want;
        sleep(1);
    }
    return 0;
}

psql_or_bail(2, "TRUNCATE spock.exception_log");
my $log_offset = -s $pg_log_n2 // 0;

# Good row on t_ok and bad row on t_bad in ONE transaction.
psql_or_bail(1,
    "BEGIN; INSERT INTO t_ok VALUES (1, 'same txn'); " .
    "INSERT INTO t_bad VALUES (1, 4294967296); COMMIT");

# A later transaction proves the worker survived and the stream moved on.
psql_or_bail(1, "INSERT INTO t_ok VALUES (2, 'after')");
ok(wait_for("SELECT count(*) FROM t_ok WHERE id = 2", '1'),
    'a later transaction replicates (worker is not crash-looping)');

is(scalar_query(2, "SELECT count(*) FROM t_ok WHERE id = 1"), '0',
    'the failed transaction is discarded as a whole (TRANSDISCARD)');
is(scalar_query(2, "SELECT count(*) FROM t_bad"), '0',
    'the bad row is not applied');

ok(scalar_query(2, "SELECT count(*) FROM spock.exception_log") > 0,
    'exception_log has entries for the discarded transaction');
like(scalar_query(2, "SELECT string_agg(error_message, ' | ') " .
                     "FROM spock.exception_log"),
    qr/does\s*not\s*match\s*the\s*4\s*bytes/,
    'exception_log records the decode failure');

# Fail rather than pass the log checks below on an empty string.
open(my $lf, '<', $pg_log_n2)
    or BAIL_OUT("cannot read subscriber log $pg_log_n2: $!");
seek($lf, $log_offset, 0);
my $log = do { local $/; <$lf> } // '';
close($lf);

like($log, qr/Transaction discarded in TRANSDISCARD mode/,
    'the transaction is reported as discarded, not applied');
unlike($log, qr/relcache reference .* is not owned by resource owner/,
    'no relcache ownership error after the discard');
unlike($log, qr/resource was not closed|relcache reference leak/,
    'the replayed good row does not log a relcache leak warning');
# The crash loop's signature is the decode failure resurfacing during replay.
# (Only that is counted: a stale replay-queue entry can make the worker
# restart once for an unrelated reason.)
my @crashes = $log =~ /error during exception handling:[^\n]*does not match/g;
cmp_ok(scalar(@crashes), '==', 0,
    'the decode failure never recurs during replay (no crash loop)');

ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 30),
    'sub_n1_n2 still replicating');

# A second bad transaction is handled the same way, and a good one still lands.
psql_or_bail(1, "INSERT INTO t_bad VALUES (2, 4294967296)");
psql_or_bail(1, "INSERT INTO t_ok VALUES (3, 'after second')");
ok(wait_for("SELECT count(*) FROM t_ok WHERE id = 3", '1'),
    'replication continues after a second decode-time failure');

system_maybe("$config->{pg_bin}/psql", '-h', $config->{host}, '-p', $p2,
    '-U', $config->{db_user}, '-d', $config->{db_name},
    '-c', "SELECT spock.sub_drop('sub_n1_n2')");

destroy_cluster('Destroy cluster after decode-time exception test');

done_testing();
