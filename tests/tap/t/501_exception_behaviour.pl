#!/usr/bin/env perl
#
# 501_exception_behaviour.pl - the three values of spock.exception_behaviour
#
# tier: pr
#
# spock.exception_behaviour decides what the apply worker does with a
# transaction in which one operation fails: discard skips only the failed
# operation and applies the rest, transdiscard discards the whole transaction
# and keeps replicating, sub_disable discards it and disables the
# subscription.  Each value is driven with a three-row INSERT transaction
# whose middle row collides with a subscriber-only row on a unique column,
# and the test asserts which rows reach the subscriber, which rows
# spock.exception_log records with which message, what spock.events and the
# server log report, and the subscription state.  A transaction larger than
# spock.exception_replay_queue_size (1MB here) is replayed from the spill
# file and still handled by the chosen behaviour.  The disabled subscription
# is recovered with sub_alter_skiplsn() and sub_enable().

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(
    create_cluster destroy_cluster psql psql_or_bail scalar_query query_rows
    set_guc sub_create sync_nodes wait_for_exception_log wait_for_sub_status
    sub_skip_failed_xact log_offset wait_for_log
);

create_cluster(2, 'two-node cluster');

psql_or_bail(1, q{
    SET spock.enable_ddl_replication = off;
    CREATE TABLE behaviour (id int PRIMARY KEY, name text UNIQUE);
    SELECT spock.repset_add_table('default', 'behaviour');
});
psql_or_bail(2, "CREATE TABLE behaviour (id int PRIMARY KEY, name text UNIQUE)");

set_guc(2, 'spock.exception_logging', 'all');
sub_create(2, 'sub_n1_n2', 1, sync_structure => 0, sync_data => 0);

psql_or_bail(1, "INSERT INTO behaviour VALUES (0, 'seed')");
ok(sync_nodes(1, 2), 'a clean transaction replicates before any exception');

# Rows of spock.exception_log for this table, ordered by command_counter:
# [id of the remote row, error_message].
sub logged_rows {
    return map { [ $_->[0], $_->[1] ] } query_rows(2,
        "SELECT (SELECT e->>'value' FROM jsonb_array_elements(remote_new_tup) e " .
        "        WHERE e->>'attname' = 'id'), error_message " .
        "FROM spock.exception_log WHERE table_name = 'behaviour' " .
        "ORDER BY command_counter");
}

sub ids_on_subscriber {
    my ($where) = @_;
    return scalar_query(2,
        "SELECT string_agg(id::text, ',' ORDER BY id) FROM behaviour WHERE $where");
}

# Switch the behaviour, then make the apply worker handle one message so
# the reloaded setting is in effect before the failing transaction.
sub use_behaviour {
    my ($value) = @_;
    set_guc(2, 'spock.exception_behaviour', $value);
    psql_or_bail(2, "TRUNCATE spock.exception_log");
    ok(sync_nodes(1, 2), "apply worker is running under exception_behaviour = $value");
}

note('discard: only the failed operation is skipped');
use_behaviour('discard');
psql_or_bail(2, "INSERT INTO behaviour VALUES (100, 'clash1')");
psql_or_bail(1, "BEGIN; INSERT INTO behaviour VALUES (1, 'ok1'), (2, 'clash1'), (3, 'ok3'); COMMIT");
ok(wait_for_exception_log(2, "table_name = 'behaviour'"), 'discard: the failed INSERT is logged');
ok(sync_nodes(1, 2), 'discard: replication continues');
is(ids_on_subscriber('id BETWEEN 1 AND 3'), '1,3',
    'discard: the rows before and after the failed one are applied');
my @rows = logged_rows();
is(scalar @rows, 1, 'discard: exactly one exception_log row');
is($rows[0][0], '2', 'discard: the logged row is the one that failed');
like($rows[0][1], qr/^\[SQLSTATE 23505\] duplicate key/, 'discard: the row carries the real error');
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating'), 'discard: subscription keeps replicating');

note('transdiscard: the whole transaction is discarded');
use_behaviour('transdiscard');
my $off = log_offset(2);
psql_or_bail(2, "INSERT INTO behaviour VALUES (101, 'clash2')");
psql_or_bail(1, "BEGIN; INSERT INTO behaviour VALUES (4, 'ok4'), (5, 'clash2'), (6, 'ok6'); COMMIT");
ok(wait_for_exception_log(2, "table_name = 'behaviour'"), 'transdiscard: the transaction is logged');
ok(sync_nodes(1, 2), 'transdiscard: replication continues');
is(ids_on_subscriber('id BETWEEN 4 AND 6'), '',
    'transdiscard: no row of the transaction is applied');
@rows = logged_rows();
is(join(',', map { $_->[0] } @rows), '4,5,6',
    'transdiscard: every row of the transaction is logged in order');
like($rows[1][1], qr/^\[SQLSTATE 23505\] duplicate key/,
     'transdiscard: the failed row carries the real error');
# The number in the collateral message is the position of the failed change
# in the transaction as the worker counts it (BEGIN is action 1, so the
# second INSERT is action 3), the same number get_pending_exceptions()
# reports as failed_action_number; it is not exception_log.command_counter.
my $failed_counter = 3;
like($rows[0][1], qr/^transdiscard: tuple discarded due to exception at command_counter $failed_counter$/,
     'transdiscard: the row before the failure points at the position of the failed change');
like($rows[2][1], qr/^transdiscard: tuple discarded due to exception at command_counter $failed_counter$/,
     'transdiscard: the row after the failure points at the position of the failed change');
is(scalar_query(2,
       "SELECT count(DISTINCT remote_xid) FROM spock.exception_log WHERE table_name = 'behaviour'"),
   '1', 'transdiscard: all three rows carry the same remote xid');
ok(wait_for_log(2, qr/Transaction discarded in TRANSDISCARD mode at LSN .* Initial error: \[SQLSTATE 23505\]/, $off),
    'transdiscard: the server log reports the discarded transaction with its initial error');
ok(scalar_query(2,
       "SELECT count(*) >= 1 FROM spock.events WHERE event_type = 'transaction_discarded' " .
       "AND subscription_name = 'sub_n1_n2' AND detail LIKE '[SQLSTATE 23505]%'"),
   'transdiscard: spock.events records transaction_discarded');
psql_or_bail(1, "INSERT INTO behaviour VALUES (7, 'ok7')");
ok(sync_nodes(1, 2) && ids_on_subscriber('id = 7') eq '7',
    'transdiscard: the next transaction is applied');
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating'), 'transdiscard: subscription keeps replicating');

note('transdiscard: a transaction larger than the replay queue is replayed from the spill file');
psql_or_bail(2, "TRUNCATE spock.exception_log");
$off = log_offset(2);
psql_or_bail(2, "INSERT INTO behaviour VALUES (102, 'clash3')");
psql_or_bail(1, "BEGIN; INSERT INTO behaviour SELECT g, 'bulk' || g FROM generate_series(1000, 30999) g; " .
                "INSERT INTO behaviour VALUES (31000, 'clash3'); COMMIT");
ok(wait_for_exception_log(2, "error_message LIKE '[SQLSTATE 23505]%'", 120),
    'spill: the failed row of the large transaction is logged');
ok(sync_nodes(1, 2, undef, 120), 'spill: replication continues');
ok(wait_for_log(2, qr/replay queue start: in-memory entries=yes, spill file=active \(spill_count=[1-9]\d*\)/, $off),
    'spill: the replay read entries from the spill file');
is(scalar_query(2, "SELECT count(*) FROM behaviour WHERE id >= 1000"), '0',
    'spill: no row of the large transaction is applied');
is(scalar_query(2, "SELECT count(*) FROM spock.exception_log WHERE table_name = 'behaviour'"),
   '30001', 'spill: every row of the large transaction is logged');
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating'), 'spill: subscription keeps replicating');

note('sub_disable: the transaction is discarded and the subscription disabled');
use_behaviour('sub_disable');
$off = log_offset(2);
psql_or_bail(2, "INSERT INTO behaviour VALUES (103, 'clash4')");
psql_or_bail(1, "BEGIN; INSERT INTO behaviour VALUES (8, 'ok8'), (9, 'clash4'), (10, 'ok10'); COMMIT");
ok(wait_for_sub_status(2, 'sub_n1_n2', 'disabled'), 'sub_disable: subscription becomes disabled');
is(scalar_query(2, "SELECT sub_enabled FROM spock.subscription WHERE sub_name = 'sub_n1_n2'"),
   'f', 'sub_disable: sub_enabled is false');
is(ids_on_subscriber('id BETWEEN 8 AND 10'), '', 'sub_disable: no row of the transaction is applied');
@rows = logged_rows();
is(join(',', map { $_->[0] } @rows), '8,9,10', 'sub_disable: every row of the transaction is logged');
like($rows[1][1], qr/^\[SQLSTATE 23505\] duplicate key/, 'sub_disable: the failed row carries the real error');
like($rows[0][1], qr/^sub_disable: tuple discarded due to exception at command_counter \d+$/,
     'sub_disable: the other rows name the behaviour and the failed command_counter');
my ($rc, $disable_msg) = psql(2,
    "SELECT error_message FROM spock.exception_log WHERE operation = 'SUB_DISABLE'");
like($disable_msg, qr/^disabling subscription sub_n1_n2 due to exception\(s\) - skip_lsn = [0-9A-F]+\/[0-9A-F]+$/,
     'sub_disable: a SUB_DISABLE row names the subscription and the skip LSN');
ok(wait_for_log(2, qr/Transaction failed, subscription will be disabled/, $off),
    'sub_disable: the server log reports the failed transaction');
ok(wait_for_log(2, qr/disabling subscription due to exceptions/, $off),
    'sub_disable: the server log reports the disabled subscription');
ok(scalar_query(2,
       "SELECT count(*) >= 1 FROM spock.events WHERE event_type = 'subscription_disabled' " .
       "AND subscription_name = 'sub_n1_n2'"),
   'sub_disable: spock.events records subscription_disabled');
is(scalar_query(2, "SELECT count(*) FROM pg_stat_activity WHERE application_name LIKE 'spock apply %'"),
   '0', 'sub_disable: the apply worker has exited');

note('sub_disable: recovery with sub_alter_skiplsn and sub_enable');
my $skipped = sub_skip_failed_xact(2, 'sub_n1_n2');
ok($skipped ne '', "sub_disable: subscription replicates again after skipping $skipped");
psql_or_bail(1, "INSERT INTO behaviour VALUES (11, 'ok11')");
ok(sync_nodes(1, 2), 'sub_disable: the next transaction is applied after recovery');
is(ids_on_subscriber('id BETWEEN 8 AND 11'), '11',
    'sub_disable: the skipped transaction stays unapplied and the next one arrives');
is(scalar_query(2, "SELECT sub_skip_lsn = '0/0'::pg_lsn FROM spock.subscription WHERE sub_name = 'sub_n1_n2'"),
   't', 'sub_disable: sub_skip_lsn is cleared once the transaction was skipped');

destroy_cluster('teardown');
done_testing();
