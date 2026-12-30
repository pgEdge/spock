#!/usr/bin/env perl
#
# 704_zodan_add_node_progress.pl - the progress a joining node is seeded with for its other providers
#
# tier: pr
#
# A node that joins by copying n1, as add_node does, must afterwards
# subscribe to every other node from the position n1 had applied from that
# node when the copy's snapshot was taken.  The sync seeds that position
# into the new node's spock.progress, read from n1's replication origin
# status right after the slot is created, while n1's apply workers are
# still paused; the pause ends after spock.pause_timeout, and the read is
# live, so taken any later it would seed a position past the snapshot and
# the new node would skip the rows between.
#
# Part one holds the sync on the new node between the slot creation and
# the copy, longer than the pause, while n1 applies a block of further rows
# from n3, and asserts that the new node still receives every row n3
# wrote and applies none twice.  Part two makes the pause run out before
# the read itself: the backend that will read the progress is stopped
# while a transaction holds the slot creation, n1 applies past the slot's
# consistent point, and the sync must refuse the position with the error
# that names the commit past the snapshot.

use strict;
use warnings;
use lib 't';
use Test::More;
use POSIX ();
use SpockTest qw(create_cluster destroy_cluster psql_or_bail scalar_query
                 node_port pg_bin scratch_dir set_guc sub_create
                 wait_for_sub_status poll_query_until sync_nodes
                 log_offset wait_for_log);

my $repsets = ['default', 'default_insert_only', 'ddl_sql'];
my $writer;
my $stopped_pid;
my $stop_file;

sub count_load { return scalar_query($_[0], "SELECT count(*) FROM load"); }

# A persistent psql fed one INSERT per line keeps n3 advancing quickly
# without a new process per row.  The feeder stops on a file rather than a
# signal: the pipe buffers a few thousand statements ahead of psql, and
# killing the feeder would leave psql running them after stop_writer()
# returned.  Closing the pipe waits for psql to finish what it has, so when
# stop_writer() returns no further row can land on n3.
sub start_writer {
    my ($node) = @_;
    $stop_file = scratch_dir('writer') . "/stop";
    unlink $stop_file;
    my $port = node_port($node);
    my $bin  = pg_bin();
    $writer = fork();
    die "fork failed: $!" unless defined $writer;
    if ($writer == 0) {
        open(my $w, '|-', "$bin/psql", '-X', '-q', '-p', $port, '-U', 'regression',
             '-d', 'regression') or POSIX::_exit(1);
        $w->autoflush(1);
        print $w "INSERT INTO load (pad) VALUES ('x');\n" until -e $stop_file;
        close($w);
        POSIX::_exit(0);
    }
}

sub stop_writer {
    return unless defined $writer;
    open(my $s, '>', $stop_file) or die "cannot create $stop_file: $!";
    close($s);
    waitpid($writer, 0);
    undef $writer;
}

# A psql session kept open for a transaction that must span other steps.
sub open_session {
    my ($node) = @_;
    my $bin = pg_bin();
    open(my $fh, '|-', "$bin/psql", '-X', '-q', '-p', node_port($node), '-U', 'regression',
         '-d', 'regression', '-o', '/dev/null') or die "cannot start psql on n$node: $!";
    $fh->autoflush(1);
    return $fh;
}

my $progress_n3 =
    "SELECT p.remote_commit_lsn FROM spock.progress p " .
    "JOIN spock.node n ON n.node_id = p.remote_node_id " .
    "WHERE n.node_name = 'n3'";

# ===========================================================================
note('the seed is the snapshot position, not a later one');
# ===========================================================================

create_cluster(3, 'three nodes: n1 applies from n3, n2 will join by copying n1');

# n1's apply worker pauses for at most this long; the sync from n1 to n2 is
# held on n2 for longer below.
set_guc(1, 'spock.pause_timeout', 2);
# A row that n2 applies although the copy already holds it is an INSERT on
# an existing key.  It is resolved, not failed, and it is recorded in
# spock.resolutions only with this setting.
set_guc(2, 'spock.save_resolutions', 'on');

# n1 applies from n3.  The table is created on n3 so that n1 gets it through
# DDL replication, as it would in a running cluster.
sub_create(1, 'sub_n1_n3', 3, repsets => $repsets, sync_structure => 0, sync_data => 0, timeout => 60);
pass('n1 replicates from n3');
psql_or_bail(3, "CREATE TABLE load (id serial PRIMARY KEY, pad text)");
ok(sync_nodes(3, 1), 'n1 has the table from n3');

# n2's subscription to n3 is created disabled, with its slot made on n3 now,
# so that n3 keeps every change from here on for n2.  This is what add_node
# does before it starts the copy.
sub_create(2, 'sub_n2_n3', 3, repsets => $repsets, sync_structure => 0, sync_data => 0,
           extra => "'{}', '0', false, false", wait => 0);
my $slot_n3 = scalar_query(2, "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n2_n3'");
ok($slot_n3 ne '', "sub_n2_n3 uses slot $slot_n3 on n3");
psql_or_bail(3, "SELECT pg_create_logical_replication_slot('$slot_n3', 'spock_output')");

start_writer(3);
ok(poll_query_until(3, "SELECT count(*) >= 50 FROM load", 't', 60), 'n3 is being written to');
# Everything n3 committed before its slot for n2 was created is on n1, so
# the copy from n1 contains it.
ok(sync_nodes(3, 1), 'n1 has applied n3 past the slot creation');

# Right after the slot is created on n1, the sync creates its replication
# origin on n2, which needs pg_replication_origin.  With that catalog locked
# on n2 the sync waits there, between the slot's snapshot and the copy, for
# as long as the lock is held.  n2 is the subscriber, so the transaction id
# the lock takes holds back no snapshot on n1.
my $lock = open_session(2);
print $lock "BEGIN;\nLOCK TABLE pg_replication_origin IN ACCESS EXCLUSIVE MODE;\n";
ok(poll_query_until(2,
    "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE relation = 'pg_replication_origin'::regclass " .
    "AND mode = 'AccessExclusiveLock' AND granted)", 't', 30),
    'pg_replication_origin is locked on n2');

sub_create(2, 'sub_n2_n1', 1, repsets => $repsets, wait => 0);
ok(poll_query_until(2,
    "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE relation = 'pg_replication_origin'::regclass AND NOT granted)",
    't', 60), 'the sync has its snapshot and waits before the copy');

# Counted after the snapshot is taken, so every row past this count was
# applied on n1 after it and is not in the copy.
my $rows_at_snapshot = count_load(1);

# Hold until n1 has applied and flushed a clear block of further rows from
# n3.  spock.progress is flushed about once a second, so a run of a few
# hundred rows takes several flushes: the table is then well past the
# snapshot, which is what a read taken after the copy would seed from.
my $target = $rows_at_snapshot + 300;
ok(poll_query_until(1, "SELECT count(*) >= $target FROM load", 't', 60),
    "n1 applied a block of further rows from n3 (>= $target)")
    or diag("n1.load=" . count_load(1) . " snapshot=$rows_at_snapshot");
isnt(wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 1), 1, 'the sync is still waiting');

print $lock "COMMIT;\n";
close($lock);
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 180), 'n2 replicates from n1');

my $resume_lsn = scalar_query(2, $progress_n3);
ok($resume_lsn ne '' && $resume_lsn ne '0/0', "n2's seeded position for n3 is $resume_lsn");
psql_or_bail(2, "SELECT pg_replication_origin_advance('$slot_n3', '$resume_lsn')");
psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n3')");
ok(wait_for_sub_status(2, 'sub_n2_n3', 'replicating', 60), 'n2 replicates from n3');

stop_writer();
ok(sync_nodes(3, 1, 'n3', 120), 'n1 has applied everything from n3');
ok(sync_nodes(3, 2, 'n3', 120), 'n2 has applied everything from n3');

# n2 must hold every row n3 ever wrote.  The rows n1 applied from n3 between
# the snapshot and the end of the copy are the ones a status read taken
# after the copy would leave out of both the copy and the resumed stream.
my $summary = "SELECT count(*), coalesce(sum(id), 0), coalesce(max(id), 0) FROM load";
my $on_n3 = scalar_query(3, $summary);
is(scalar_query(1, $summary), $on_n3, 'n1 has every row n3 wrote');
is(scalar_query(2, $summary), $on_n3, 'n2 has every row n3 wrote')
    or diag("n3=$on_n3 n2=" . scalar_query(2, $summary) . " seed=$resume_lsn snapshot_rows=$rows_at_snapshot");
is(scalar_query(2, "SELECT count(*) FROM spock.resolutions WHERE relname LIKE '%load'"), '0',
   'no row from n3 was applied twice on n2');

psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n3')");
psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1')");
psql_or_bail(1, "SELECT spock.sub_disable('sub_n1_n3')");
destroy_cluster('teardown of the first cluster');

# ===========================================================================
note('a read after the pause ran out is refused');
# ===========================================================================

create_cluster(3, 'three nodes again: n1 applies from n3, n2 will join by copying n1');
set_guc(1, 'spock.pause_timeout', 1);

sub_create(1, 'sub_n1_n3', 3, repsets => $repsets, sync_structure => 0, sync_data => 0, timeout => 60);
pass('n1 replicates from n3');
psql_or_bail(3, "CREATE TABLE load (id serial PRIMARY KEY, pad text)");
ok(sync_nodes(3, 1), 'n1 has the table from n3');

start_writer(3);
ok(poll_query_until(1, "SELECT count(*) >= 50 FROM load", 't', 60), 'n1 applies what n3 writes');

# CREATE_REPLICATION_SLOT waits for every transaction that has a transaction
# id when it starts.  This one has an id and writes nothing.
my $hold = open_session(1);
print $hold "BEGIN;\nSELECT txid_current();\n";
ok(poll_query_until(1,
    "SELECT count(*) FROM pg_stat_activity WHERE state = 'idle in transaction' AND backend_xid IS NOT NULL",
    '1', 30), 'a transaction with a transaction id is open on n1');

my $n1_log = log_offset(1);
my $n2_log = log_offset(2);
sub_create(2, 'sub_n2_n1', 1, repsets => $repsets, wait => 0);

# The sync has paused the workers and waits in CREATE_REPLICATION_SLOT.  Its
# other connection to n1 has run the pause and is idle; the read comes on it.
ok(poll_query_until(1,
    "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'sub_n2_n1_snap' " .
    "AND backend_type = 'walsender' AND state = 'active' AND query LIKE 'CREATE_REPLICATION_SLOT%'",
    '1', 60), 'the sync waits for its slot on n1');
$stopped_pid = scalar_query(1,
    "SELECT pid FROM pg_stat_activity WHERE application_name = 'sub_n2_n1_snap' " .
    "AND backend_type = 'client backend' AND state = 'idle' AND query LIKE '%pause_apply_workers%'");
like($stopped_pid, qr/^\d+$/, 'found the backend on n1 that will read the progress')
    or BAIL_OUT('cannot find the backend to stop');
kill 'STOP', $stopped_pid;

ok(wait_for_log(1, qr/apply worker pause timed out/, $n1_log, 30),
   "n1's apply worker resumed when its pause ran out");

# Let the slot be created, then let n1 apply past its consistent point.  A
# slot has a confirmed position only once it has reached that point.
print $hold "COMMIT;\n";
close($hold);
my $slot_n1 = scalar_query(2, "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n2_n1'");
ok(poll_query_until(1,
    "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$slot_n1' AND confirmed_flush_lsn IS NOT NULL",
    '1', 60), "the slot $slot_n1 is created on n1");

my $rows_after_slot = count_load(1);
$target = $rows_after_slot + 20;
ok(poll_query_until(1, "SELECT count(*) >= $target FROM load", 't', 60),
   'n1 applied further rows from n3 after the slot was created')
    or diag("n1.load=" . count_load(1) . " after_slot=$rows_after_slot");

kill 'CONT', $stopped_pid;
undef $stopped_pid;

ok(wait_for_log(2, qr/committed at [0-9A-F]+\/[0-9A-F]+, past the snapshot at/, $n2_log, 60),
   'the sync fails: a commit on n1 is past the snapshot');

stop_writer();
psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1')");
psql_or_bail(1, "SELECT spock.sub_disable('sub_n1_n3')");

destroy_cluster('teardown');
done_testing();

END {
    local $?;
    kill 'CONT', $stopped_pid if defined $stopped_pid;
    stop_writer() if defined $writer;
}
