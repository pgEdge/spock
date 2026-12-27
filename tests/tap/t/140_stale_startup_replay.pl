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
# Test 140: a STARTUP message left in the replay queue does not break the
#           exception replay of a later transaction
# =============================================================================
# The apply worker queues every message it receives, including the STARTUP
# message that opens the connection.  STARTUP carries no remote_insert_lsn, so
# replaying it later, once protocol v5 is negotiated, misparses it and the
# worker dies with "unknown action".  It also registers its
# before_shmem_exit callback a second time.
#
# The first transaction after a reconnect that fails on the subscriber is
# replayed from the queue, so: put a subscriber-only CHECK constraint in the
# way, reconnect the worker (sub_disable / sub_enable) and send a row that
# breaks it.  The row must land in exception_log and the next good row must
# replicate.
# =============================================================================

create_cluster(2, 'Create 2-node cluster for stale STARTUP replay test');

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

psql_or_bail(1,
    "SET spock.enable_ddl_replication = off; " .
    "CREATE TABLE t (id int PRIMARY KEY, v int); " .
    "SELECT spock.repset_add_table('default', 't')");
# The constraint exists on the subscriber only.
psql_or_bail(2, "CREATE TABLE t (id int PRIMARY KEY, v int CHECK (v >= 0))");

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

# Reconnect the worker so its queue starts with a fresh STARTUP message.
# sub_disable/sub_enable only change the catalog (immediate = false), so wait
# for the old apply worker to exit and a new one to start; otherwise the old
# worker, past its STARTUP message, could apply the failing row and the test
# would pass without exercising the replay.
my $apply_pid_sql = "SELECT coalesce(string_agg(pid::text, ','), '') " .
    "FROM pg_stat_activity WHERE backend_type LIKE 'spock apply%'";
my $old_pid = scalar_query(2, $apply_pid_sql);
ok($old_pid ne '', "an apply worker is running (pid $old_pid)");
psql_or_bail(2, "SELECT spock.sub_disable('sub_n1_n2')");
ok(wait_for($apply_pid_sql, ''), 'the old apply worker exits after sub_disable');
psql_or_bail(2, "SELECT spock.sub_enable('sub_n1_n2')");
my $new_pid = '';
for (1 .. 30) {
    $new_pid = scalar_query(2, $apply_pid_sql) // '';
    last if $new_pid ne '';
    sleep(1);
}
ok($new_pid ne '' && $new_pid ne $old_pid,
    "a new apply worker starts after sub_enable (pid $new_pid)");
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 30),
    'sub_n1_n2 replicating again after reconnect');

psql_or_bail(2, "TRUNCATE spock.exception_log");
my $log_offset = -s $pg_log_n2 // 0;

# Violates the subscriber-only CHECK constraint.
psql_or_bail(1, "INSERT INTO t VALUES (1, -1)");
my $got = 0;
for (1 .. 30) {
    my $n = scalar_query(2, "SELECT count(*) FROM spock.exception_log");
    if (defined $n && $n > 0) { $got = 1; last; }
    sleep(1);
}
ok($got, 'the row that breaks the constraint is logged in exception_log');

psql_or_bail(1, "INSERT INTO t VALUES (2, 2)");
ok(wait_for("SELECT count(*) FROM t WHERE id = 2", '1'),
    'the next good row replicates');
is(scalar_query(2, "SELECT count(*) FROM t WHERE id = 1"), '0',
    'the bad row is not applied');

# Fail rather than pass the log check below on an empty string.
open(my $lf, '<', $pg_log_n2)
    or BAIL_OUT("cannot read subscriber log $pg_log_n2: $!");
seek($lf, $log_offset, 0);
my $log = do { local $/; <$lf> } // '';
close($lf);
unlike($log, qr/unknown action of type/,
    'the worker never hits "unknown action" replaying the queue');
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 30),
    'sub_n1_n2 still replicating');

system_maybe("$config->{pg_bin}/psql", '-h', $config->{host}, '-p', $p2,
    '-U', $config->{db_user}, '-d', $config->{db_name},
    '-c', "SELECT spock.sub_drop('sub_n1_n2')");

destroy_cluster('Destroy cluster after stale STARTUP replay test');

done_testing();
