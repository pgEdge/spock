use strict;
use warnings;
use Test::More;
use lib '.';
use SpockTest qw(
    create_cluster destroy_cluster
    get_test_config scalar_query psql_or_bail
);

# =============================================================================
# Test 135: spock.replay_set_origin() session-origin lifecycle
#
# Reproduces the crash reported for PR #884: assigning the session
# replication origin without replorigin_session_setup() left
# session_replication_state NULL and crashed the session at commit, when
# RecordTransactionCommit() called replorigin_session_advance() -- taking
# every backend down with the postmaster.
#
# With the fix the origin is attached through replorigin_session_setup() and
# detached by a transaction callback:
#
#   1. the original repro (BEGIN; set origin; INSERT; COMMIT) survives,
#   2. the replaying commit is attributed to the remote origin,
#   3. the origin is restored after the commit (later writes are local),
#   4. a cancelled replay (statement timeout) detaches the origin again,
#   5. an unknown origin is refused with a clean error.
# =============================================================================

create_cluster(1, 'Create 1-node cluster for replay origin test');

my $config = get_test_config();
my $port   = $config->{node_ports}[0];

# psql with stderr captured; errors are printed there and run_on_node would
# lose them.
sub psql_out {
    my ($sql) = @_;
    return `$config->{pg_bin}/psql -X -p $port -d $config->{db_name} -t -c "$sql" 2>&1`;
}

psql_or_bail(1, "SELECT pg_replication_origin_create('replay_repro_origin')");
my $roident = scalar_query(1,
    "SELECT pg_replication_origin_oid('replay_repro_origin')");
ok($roident =~ /^\d+$/, 'test origin created');

# 1. The reported repro.  Pre-fix this crashed the session at commit.
psql_or_bail(1, "CREATE TABLE replay_probe (id int PRIMARY KEY, val text)");
my $repro = psql_out("BEGIN; SELECT spock.replay_set_origin($roident); " .
                     "INSERT INTO replay_probe VALUES (1, 'replayed'); COMMIT;");
unlike($repro, qr/terminating connection|could not send|server closed/i,
    'commit with attached replay origin does not crash the session');

# 2. The replaying commit carries the remote origin.
my $origin_of = scalar_query(1,
    "SELECT roident FROM pg_xact_commit_timestamp_origin(" .
    "(SELECT xmin FROM replay_probe WHERE id = 1))");
is($origin_of, $roident, 'replaying commit attributed to the remote origin');

# 3. The origin is restored after the commit.
psql_or_bail(1, "INSERT INTO replay_probe VALUES (2, 'local-after')");
my $origin_after = scalar_query(1,
    "SELECT roident FROM pg_xact_commit_timestamp_origin(" .
    "(SELECT xmin FROM replay_probe WHERE id = 2))");
is($origin_after, '0', 'origin restored after the replaying transaction');

# 4. A cancelled replay detaches the origin.
my $cancel = psql_out("BEGIN; SET LOCAL statement_timeout = '50ms'; " .
                      "SELECT spock.replay_set_origin($roident); " .
                      "SELECT pg_sleep(0.5);");
like($cancel, qr/canceling statement due to statement timeout/,
    'replay cancelled by statement timeout');
psql_or_bail(1, "INSERT INTO replay_probe VALUES (3, 'after-cancel')");
my $origin_cancel = scalar_query(1,
    "SELECT roident FROM pg_xact_commit_timestamp_origin(" .
    "(SELECT xmin FROM replay_probe WHERE id = 3))");
is($origin_cancel, '0', 'origin detached after a cancelled replay');

# 5. An unknown origin is refused cleanly; the session lives on.
my $unknown = psql_out("SELECT spock.replay_set_origin(12345678)");
like($unknown, qr/does not exist/i, 'unknown origin refused cleanly');
is(scalar_query(1, "SELECT 1"), '1', 'session survives the refused attach');

destroy_cluster('Destroy 1-node cluster');
done_testing();
