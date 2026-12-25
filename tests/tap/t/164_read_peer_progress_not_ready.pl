use strict;
use warnings;
use Test::More;
use lib '.';
use lib 't';
use SpockTest qw(
    create_cluster destroy_cluster get_test_config
    psql_or_bail scalar_query wait_for_sub_status
    poll_query_until sync_nodes
);

# =============================================================================
# Test: 164_read_peer_progress_not_ready.pl
#
# spock.read_peer_progress() reports the position a new node can resume from
# for each peer of its provider.
#
# 1. While the provider still copies from the peer, its replication origin
#    already names the position of its slot, but the copied rows are not
#    committed.  The function must report 0/0.
# 2. Once that sync is done it must report the position of the origin.
# 3. With a second subscription from the same peer it must return one row,
#    with the lowest position.
# =============================================================================

create_cluster(2, 'Create 2-node Spock cluster');

my $config  = get_test_config();
my $host    = $config->{host};
my $dbname  = $config->{db_name};
my $db_user = $config->{db_user};
my $pg_bin  = $config->{pg_bin};
my @port    = @{$config->{node_ports}};
my $dsn_n2  = "host=$host dbname=$dbname port=$port[1] user=$db_user " .
              "password=$config->{db_password}";

my $origin_lsn =
    "(SELECT s.remote_lsn FROM pg_replication_origin_status s " .
    "JOIN spock.subscription ON sub_slot_name = s.external_id " .
    "WHERE sub_name = 'sub_n1_n2')";

# The first row is a header without a peer.  No node has the id 1.
my $peers =
    "FROM spock.read_peer_progress('no_slot', " .
    "(SELECT node_id FROM spock.local_node), 1::oid) " .
    "WHERE remote_node_id IS NOT NULL";

psql_or_bail($_, "CREATE TABLE load (id int PRIMARY KEY)") for 1, 2;
psql_or_bail(2, "INSERT INTO load SELECT generate_series(1, 3)");

# ---------- 1. the provider is still in its initial sync ----------

# SHARE blocks the COPY into the table on n1.  Closing the session lets go.
open(my $lock, '|-', "$pg_bin/psql", '-X', '-q', '-h', $host, '-p', $port[0],
    '-U', $db_user, '-d', $dbname, '-o', '/dev/null')
    or die "cannot start psql on n1: $!";
$lock->autoflush(1);
print $lock "BEGIN;\nLOCK TABLE load IN SHARE MODE;\n";
ok(poll_query_until(1, "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE " .
    "relation = 'load'::regclass AND mode = 'ShareLock' AND granted)", 't', 30),
    'load is locked on n1');

psql_or_bail(1, "SELECT spock.sub_create('sub_n1_n2', '$dsn_n2', " .
    "ARRAY['default', 'default_insert_only'], false, true)");
ok(poll_query_until(1, "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE " .
    "relation = 'load'::regclass AND NOT granted)", 't', 60),
    'the copy from n2 to n1 is held');
is(scalar_query(1, "SELECT $origin_lsn > '0/0'"), 't',
    "n1's origin for n2 is already set");
is(scalar_query(1, "SELECT count(*) $peers"), '1', 'n2 is reported once');
is(scalar_query(1, "SELECT remote_commit_lsn = '0/0' $peers"), 't',
    'no position is reported for a sync that is not done');

# ---------- 2. the sync is done ----------

print $lock "COMMIT;\n";
close($lock);
ok(wait_for_sub_status(1, 'sub_n1_n2', 'replicating', 60),
    'n1 replicates from n2');
psql_or_bail(2, "INSERT INTO load VALUES (4)");
ok(sync_nodes(2, 1, 'n2', 60), 'n1 has applied everything from n2');
is(scalar_query(1, "SELECT remote_commit_lsn > '0/0' AND " .
    "remote_commit_lsn = $origin_lsn $peers"), 't',
    "the position of n1's origin is reported");

# ---------- 3. two subscriptions from the same peer ----------

# Disabled, so it has applied nothing.
psql_or_bail(1, "SELECT spock.sub_create('sub_n1_n2_ddl', '$dsn_n2', " .
    "ARRAY['ddl_sql'], false, false, '{}', '0', false, false)");
is(scalar_query(1, "SELECT count(*) $peers"), '1',
    'n2 is still reported once');
is(scalar_query(1, "SELECT remote_commit_lsn = '0/0' $peers"), 't',
    'the lowest position is reported');

destroy_cluster('Destroy test cluster');
done_testing();
