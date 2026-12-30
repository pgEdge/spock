#!/usr/bin/env perl
#
# 304_apply_replay_queue_spill.pl - replay queue spill to disk (spock.exception_replay_queue_size)
#
# tier: pr
#
# The apply worker keeps every message of the transaction it is applying in
# a replay queue, so that after an exception the transaction can be
# replayed under the configured exception behaviour.  The queue is held in
# memory up to spock.exception_replay_queue_size megabytes; past that the
# remaining entries go to a temporary file (BufFile) that the replay reads
# back in order.  With the harness setting of 1MB the test drives a
# transaction larger than that and asserts it spills (the worker logs the
# activation and PostgreSQL logs the temporary file), that it applies
# completely, that a small transaction stays in memory, that an exception
# in a spilled transaction is replayed from the file and discarded as a
# whole under transdiscard, and that size 0 disables spilling.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(
    create_cluster destroy_cluster
    psql_or_bail scalar_query run_on_node sub_create set_guc sync_nodes
    wait_for_sub_status wait_for_table_count wait_for_exception_log
    log_offset log_since wait_for_log log_matches
    apply_worker_pid restart_apply_worker
);

my $SPILL = qr/replay queue spill activated: in-memory \d+ bytes exceeds 1 MB limit/;
my $TEMP_FILE = qr/temporary file: path ".*pgsql_tmp.*", size \d+/;

# ~110 bytes a row, 20000 rows: about 2MB of messages in one transaction.
my $BIG_ROWS = 20000;
sub big_insert {
    my ($from) = @_;
    my $to = $from + $BIG_ROWS - 1;
    return "INSERT INTO spill SELECT g, repeat('x', 100) FROM generate_series($from, $to) g";
}

create_cluster(2, 'provider and subscriber cluster');

note('GUC');

is(scalar_query(2, "SHOW spock.exception_replay_queue_size"), '1MB',
   'the replay queue limit is 1MB on the subscriber');

psql_or_bail($_, "CREATE TABLE spill (id int PRIMARY KEY, payload text)") for 1, 2;
sub_create(2, 'sub_spill', 1, repsets => ['default'], sync_structure => 0, sync_data => 0);

note('a large transaction spills and applies completely');

my $off = log_offset(2);
my $pid = apply_worker_pid(2, 'sub_spill');
psql_or_bail(1, big_insert(1));
ok(wait_for_table_count(2, 'spill', $BIG_ROWS, 120), "all $BIG_ROWS rows of the transaction applied");
ok(wait_for_log(2, $SPILL, $off, 10), 'the apply worker reports the replay queue spill');
ok(wait_for_log(2, qr/\[$pid\].*$TEMP_FILE/, $off, 10),
   'the apply worker released a temporary file after the commit');
is(scalar_query(2, "SELECT sub_enabled FROM spock.subscription WHERE sub_name = 'sub_spill'"), 't',
   'the subscription stays enabled');

note('a small transaction stays in memory');

$off = log_offset(2);
psql_or_bail(1, "INSERT INTO spill SELECT g, 'small' FROM generate_series($BIG_ROWS + 1, $BIG_ROWS + 10) g");
ok(sync_nodes(1, 2), 'the small transaction applied');
is(scalar_query(2, "SELECT count(*) FROM spill"), $BIG_ROWS + 10, 'ten more rows on the subscriber');
is(log_matches(2, $SPILL, $off), 0, 'no spill for a transaction under the limit');

note('an exception in a spilled transaction is replayed from the file');

set_guc(2, 'spock.exception_behaviour', 'transdiscard');
restart_apply_worker(2, 'sub_spill');
ok(wait_for_sub_status(2, 'sub_spill', 'replicating', 60), 'worker restarted under transdiscard');

# Only the subscriber rejects the last row of the next big transaction, so
# the error surfaces after every entry has been queued and spilled.
my $bad = 2 * $BIG_ROWS + 10;
psql_or_bail(2, "ALTER TABLE spill ADD CONSTRAINT spill_no_last CHECK (id <> $bad)");
my $before = scalar_query(2, "SELECT count(*) FROM spill");

$off = log_offset(2);
psql_or_bail(1, big_insert($BIG_ROWS + 11));
ok(wait_for_log(2, $SPILL, $off, 60), 'the failing transaction spilled');
ok(wait_for_log(2, qr/caught initial exception - \[SQLSTATE 23514\].*spill_no_last/, $off, 60),
   'the check violation on the last row is caught after the whole transaction was queued');
# The worker exits on the first exception and the restarted one re-streams
# the transaction under the try block, queuing and spilling it again.
ok(wait_for_log(2, qr/Transaction discarded in TRANSDISCARD mode/, $off, 60),
   'the replayed transaction is discarded as a whole');
cmp_ok(log_matches(2, $SPILL, $off), '>=', 2, 'the replay under the try block spilled again');
ok(wait_for_exception_log(2, "table_name = 'spill'", 30),
   'the discard is recorded in spock.exception_log');
like(run_on_node(2, "SELECT max(error_message) FROM spock.exception_log WHERE table_name = 'spill'"),
     qr/transdiscard: tuple discarded due to exception at command_counter \d+/,
     'the exception_log entry says the tuple was discarded by transdiscard');

psql_or_bail(1, "INSERT INTO spill VALUES ($bad + 1, 'after discard')");
ok(sync_nodes(1, 2, undef, 120), 'the subscriber moves on past the discarded transaction');
is(scalar_query(2, "SELECT count(*) FROM spill"), $before + 1,
   'none of the discarded rows is on the subscriber, the next transaction is');
is(scalar_query(2, "SELECT sub_enabled FROM spock.subscription WHERE sub_name = 'sub_spill'"), 't',
   'the subscription is still enabled after the discard');

note('spilling disabled with a limit of 0');

psql_or_bail(2, "ALTER TABLE spill DROP CONSTRAINT spill_no_last");
set_guc(2, 'spock.exception_replay_queue_size', '0');
restart_apply_worker(2, 'sub_spill');
ok(wait_for_sub_status(2, 'sub_spill', 'replicating', 60), 'worker restarted with spilling off');
is(scalar_query(2, "SHOW spock.exception_replay_queue_size"), '0', 'the limit is 0');

$off = log_offset(2);
$before = scalar_query(2, "SELECT count(*) FROM spill");
psql_or_bail(1, big_insert($bad + 2));
ok(wait_for_table_count(2, 'spill', $before + $BIG_ROWS, 120), 'the large transaction applied without a limit');
is(log_matches(2, qr/replay queue spill activated/, $off), 0, 'nothing spilled with the limit at 0');

destroy_cluster('teardown');
done_testing();
