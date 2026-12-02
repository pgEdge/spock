use strict;
use warnings;
use Test::More;
use POSIX ();
use File::Temp ();
use lib '.';
use lib 't';
use SpockTest qw(
    create_cluster destroy_cluster get_test_config
    psql_or_bail scalar_query wait_for_sub_status
    poll_query_until sync_nodes log_offset wait_for_log
);

# =============================================================================
# Test: 126_add_node_progress_pause_expired.pl
#
# n1 subscribes to n3, and n3 is written to throughout.  n2 joins by copying
# n1.  The sync pauses n1's apply workers, creates its slot on n1, and then
# reads the position n1 has applied from n3 out of n1's replication origin
# status.  That read is live, so it is only right while the workers are
# still paused.  A commit n1 applies after the slot's consistent point is not
# in the copy, and a position that includes it would make n2 skip it.
#
# The sync checks this: it compares the local LSN of the last applied commit
# with the slot's consistent point, and fails when the commit is past it.
#
# The test makes the pause run out.  spock.pause_timeout is 1s on n1.  An
# open transaction with a transaction id on n1 holds the slot creation, and
# while the sync waits there, the backend on n1 that will do the read is
# stopped.  The pause expires and n1 applies again.  Then the transaction
# ends, the slot is created, and n1 applies further rows before the stopped
# backend is let go.  The read then sees a commit past the consistent point,
# and the sync must fail with the error that says so.
# =============================================================================

create_cluster(3, 'Create 3-node Spock cluster');

my $config      = get_test_config();
my $host        = $config->{host};
my $dbname      = $config->{db_name};
my $db_user     = $config->{db_user};
my $db_password = $config->{db_password};
my $pg_bin      = $config->{pg_bin};
my @port        = @{$config->{node_ports}};
my $repsets     = "ARRAY['default', 'default_insert_only', 'ddl_sql']";

my $writer;
my $stopped_pid;

sub dsn {
    my ($node) = @_;
    return "host=$host dbname=$dbname port=$port[$node - 1] " .
           "user=$db_user password=$db_password";
}

sub count_load { return scalar_query($_[0], "SELECT count(*) FROM load"); }

psql_or_bail(1, "ALTER SYSTEM SET spock.pause_timeout = 1");
psql_or_bail(1, "SELECT pg_reload_conf()");

psql_or_bail(1, "SELECT spock.sub_create('sub_n1_n3', '" . dsn(3) . "', " .
    "$repsets, false, false)");
ok(wait_for_sub_status(1, 'sub_n1_n3', 'replicating', 60),
    'n1 replicates from n3');

psql_or_bail(3, "CREATE TABLE load (id serial PRIMARY KEY, pad text)");
ok(sync_nodes(3, 1), 'n1 has the table from n3');

# ---------- a steady writer on n3 ----------
#
# The feeder stops on a file, not a signal; see 125_add_node_progress_snapshot.

my $stop_dir = File::Temp::tempdir(CLEANUP => 1);
my $stop_file = "$stop_dir/stop";
$writer = fork();
die "fork failed: $!" unless defined $writer;
if ($writer == 0)
{
    open(my $w, '|-', "$pg_bin/psql", '-X', '-q', '-h', $host, '-p', $port[2],
        '-U', $db_user, '-d', $dbname) or POSIX::_exit(1);
    $w->autoflush(1);
    print $w "INSERT INTO load (pad) VALUES ('x');\n" until -e $stop_file;
    close($w);
    POSIX::_exit(0);
}

sub stop_writer {
    return unless defined $writer;
    open(my $s, '>', $stop_file) or die "cannot create $stop_file: $!";
    close($s);
    waitpid($writer, 0);
    undef $writer;
}

ok(poll_query_until(1, "SELECT count(*) >= 50 FROM load", 't', 60),
    'n1 applies what n3 writes');

# ---------- hold the slot creation on n1 ----------

# CREATE_REPLICATION_SLOT waits for every transaction that has a transaction
# id when it starts.  This one has an id and writes nothing.
open(my $hold, '|-', "$pg_bin/psql", '-X', '-q', '-h', $host,
    '-p', $port[0], '-U', $db_user, '-d', $dbname, '-o', '/dev/null')
    or die "cannot start psql on n1: $!";
$hold->autoflush(1);
print $hold "BEGIN;\nSELECT txid_current();\n";
ok(poll_query_until(1,
    "SELECT count(*) FROM pg_stat_activity " .
    "WHERE state = 'idle in transaction' AND backend_xid IS NOT NULL", '1', 30),
    'a transaction with a transaction id is open on n1');

my $n1_log = log_offset(1);
my $n2_log = log_offset(2);

psql_or_bail(2, "SELECT spock.sub_create('sub_n2_n1', '" . dsn(1) . "', " .
    "$repsets, true, true)");

# The sync has paused the workers and waits in CREATE_REPLICATION_SLOT.  Its
# other connection to n1 has run the pause and is idle; the read comes on it.
ok(poll_query_until(1,
    "SELECT count(*) FROM pg_stat_activity " .
    "WHERE application_name = 'sub_n2_n1_snap' " .
    "AND backend_type = 'walsender' AND state = 'active' " .
    "AND query LIKE 'CREATE_REPLICATION_SLOT%'", '1', 60),
    'the sync waits for its slot on n1');
$stopped_pid = scalar_query(1,
    "SELECT pid FROM pg_stat_activity " .
    "WHERE application_name = 'sub_n2_n1_snap' " .
    "AND backend_type = 'client backend' AND state = 'idle' " .
    "AND query LIKE '%pause_apply_workers%'");
like($stopped_pid, qr/^\d+$/, 'found the backend on n1 that will read the progress')
    or BAIL_OUT('cannot find the backend to stop');
kill 'STOP', $stopped_pid;

# ---------- the pause runs out ----------

ok(wait_for_log(1, qr/apply worker pause timed out/, $n1_log, 30),
    "n1's apply worker resumed when its pause ran out");

# Let the slot be created, then let n1 apply past its consistent point.
print $hold "COMMIT;\n";
close($hold);
# A slot has a confirmed position only once it has reached its consistent
# point.
my $slot_n1 = scalar_query(2,
    "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n2_n1'");
ok(poll_query_until(1,
    "SELECT count(*) FROM pg_replication_slots " .
    "WHERE slot_name = '$slot_n1' AND confirmed_flush_lsn IS NOT NULL", '1', 60),
    "the slot $slot_n1 is created on n1");

my $rows_after_slot = count_load(1);
my $target = $rows_after_slot + 20;
ok(poll_query_until(1, "SELECT count(*) >= $target FROM load", 't', 60),
    'n1 applied further rows from n3 after the slot was created')
    or diag("n1.load=" . count_load(1) . " after_slot=$rows_after_slot");

kill 'CONT', $stopped_pid;
undef $stopped_pid;

# ---------- the sync refuses the position ----------

ok(wait_for_log(2, qr/committed at [0-9A-F]+\/[0-9A-F]+, past the snapshot at/,
                $n2_log, 60),
    'the sync fails: a commit on n1 is past the snapshot');

stop_writer();

# ---------- cleanup ----------

psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1')");
psql_or_bail(1, "SELECT spock.sub_disable('sub_n1_n3')");

destroy_cluster('Destroy test cluster');
done_testing();

END {
    local $?;
    kill 'CONT', $stopped_pid if defined $stopped_pid;
    stop_writer() if defined $writer;
}
