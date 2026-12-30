#!/usr/bin/env perl
#
# 203_sync_resync_table.pl - resynchronisation of one table of a subscription
#
# tier: pr
#
# spock.sub_resync_table() marks a table of a subscription for a new copy
# from the provider, truncating it first unless told not to, and the apply
# worker starts a sync worker that copies the table from a snapshot of the
# slot, waits for the apply worker to pass that position, and marks it
# ready.  spock.sub_alter_sync() does the same for every table of the
# subscription's sets that has no sync status yet.  The test drives one
# provider and one subscriber and asserts the rows and status after a
# resync with and without truncate, the sync of a table added to a set
# without a data copy, the refusal of a second resync while one is running,
# a copy that fails (the status is 'f' and table_wait_for_sync() raises an
# error) and its retry, the refusal when the subscriber is read-only (the
# table must not be truncated first) while a read-only provider is fine,
# and the catch-up transaction: the transaction the apply worker answers
# the sync worker on used to be taken for a failed one from the shared
# exception log entry, so its changes were discarded or the subscription
# disabled.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster sub_create psql_or_bail
                 psql_ok psql_fails scalar_query sync_nodes poll_query_until
                 set_guc reset_guc psql_session log_offset wait_for_log);

create_cluster(2, 'two-node cluster');
sub_create(2, 'sub_n2_n1', 1, sync_structure => 0, sync_data => 0);

my $sub    = 'sub_n2_n1';
my $status = "SELECT sync_status FROM spock.local_sync_status " .
             "WHERE sync_relname = 'resync_t'";

psql_or_bail(1, "CREATE TABLE resync_t (id int PRIMARY KEY, v int)");
psql_or_bail(1, "INSERT INTO resync_t SELECT g, 0 FROM generate_series(1, 100) g");
ok(sync_nodes(1, 2), 'the table and its rows reach the subscriber');
is(scalar_query(2, "SELECT count(*) FROM resync_t"), '100', 'the subscriber has 100 rows');
is(scalar_query(2, "SELECT count(*) FROM spock.local_sync_status " .
                   "WHERE sync_relname = 'resync_t'"), '0',
   'a table that replicates without a copy has no sync status');

# Rows the provider writes in repair mode are not replicated, so they are
# only on the subscriber after a copy.
sub provider_only_row {
    my ($id) = @_;
    psql_or_bail(1, "BEGIN; SELECT spock.repair_mode(true); " .
                    "INSERT INTO resync_t VALUES ($id, -1); COMMIT");
}

note('resync with truncate');
provider_only_row(101);
ok(sync_nodes(1, 2), 'the subscriber is caught up');
is(scalar_query(2, "SELECT count(*) FROM resync_t"), '100',
   'the row written in repair mode did not replicate');
is(scalar_query(2, "SELECT spock.sub_resync_table('$sub', 'resync_t')"), 't',
   'sub_resync_table() returns true');
psql_ok(2, "SELECT spock.table_wait_for_sync('$sub', 'resync_t')",
        'table_wait_for_sync() returns once the copy is done');
is(scalar_query(2, "SELECT count(*) FROM resync_t"), '101',
   'the subscriber has the provider rows after the resync');
is(scalar_query(2, "SELECT sync_kind::text || ':' || sync_status::text || ':' || " .
                   "(sync_statuslsn <> '0/0') FROM spock.local_sync_status " .
                   "WHERE sync_relname = 'resync_t'"), 'd:r:true',
   'the table has a ready sync status of kind data with the LSN of the copy');
is(scalar_query(2, "SELECT status FROM spock.sub_show_table('$sub', 'resync_t')"),
   'replicating', 'sub_show_table() reports the table as replicating');
psql_or_bail(1, "INSERT INTO resync_t VALUES (102, 0)");
ok(sync_nodes(1, 2), 'the subscriber applies after the resync');
is(scalar_query(2, "SELECT count(*) FROM resync_t"), '102',
   'a row written after the resync replicates');

note('resync without truncate');
psql_or_bail(2, "DELETE FROM resync_t");
is(scalar_query(2, "SELECT spock.sub_resync_table('$sub', 'resync_t', false)"), 't',
   'sub_resync_table() without truncate returns true');
psql_ok(2, "SELECT spock.table_wait_for_sync('$sub', 'resync_t')",
        'the copy without truncate completes');
is(scalar_query(2, "SELECT count(*) FROM resync_t"), '102',
   'the emptied table holds the provider rows again');

note('sub_alter_sync() for a table added without a data copy');
for my $node (1, 2) {
    psql_or_bail($node, "SET spock.enable_ddl_replication = off; " .
                        "CREATE TABLE later_t (id int PRIMARY KEY)");
}
psql_or_bail(1, "INSERT INTO later_t SELECT generate_series(1, 10)");
psql_or_bail(1, "SELECT spock.repset_add_table('default', 'later_t', false)");
is(scalar_query(2, "SELECT count(*) FROM later_t"), '0',
   'adding without synchronize_data copies nothing');
is(scalar_query(2, "SELECT spock.sub_alter_sync('$sub')"), 't',
   'sub_alter_sync() returns true');
psql_ok(2, "SELECT spock.table_wait_for_sync('$sub', 'later_t')",
        'the table added without a copy is synchronized');
is(scalar_query(2, "SELECT count(*) FROM later_t"), '10',
   'the subscriber has its rows');
is(scalar_query(2, "SELECT sync_kind::text || ':' || sync_status::text " .
                   "FROM spock.local_sync_status WHERE sync_relname = 'later_t'"),
   'd:r', 'the table has a ready sync status of kind data');

note('a second resync while one is running');
# A SHARE lock on the subscriber holds the sync worker's COPY and the
# resync without truncate does not need a stronger lock.
psql_or_bail(2, "DELETE FROM resync_t");
my $holder = psql_session(2);
print $holder "BEGIN;\nLOCK TABLE resync_t IN SHARE MODE;\n";
ok(poll_query_until(2,
    "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE relation = 'resync_t'::regclass " .
    "AND mode = 'ShareLock' AND granted)"), 'the table is locked on the subscriber');
psql_or_bail(2, "SELECT spock.sub_resync_table('$sub', 'resync_t', false)");
ok(poll_query_until(2,
    "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE relation = 'resync_t'::regclass " .
    "AND NOT granted)"), 'the sync worker waits for the lock');
psql_fails(2, "SELECT spock.sub_resync_table('$sub', 'resync_t', false)",
           qr/table public\.resync_t is already being synchronized/,
           'a second resync of a table being synchronized is refused');
print $holder "COMMIT;\n";
close($holder);
psql_ok(2, "SELECT spock.table_wait_for_sync('$sub', 'resync_t')",
        'the held copy completes once the lock is released');
is(scalar_query(2, "SELECT count(*) FROM resync_t"), '102',
   'the table holds the provider rows');

note('a copy that fails');
# Without truncate the copy runs into the rows that are already there.
my $log_off = log_offset(2);
psql_or_bail(2, "SELECT spock.sub_resync_table('$sub', 'resync_t', false)");
ok(wait_for_log(2, qr/duplicate key value violates unique constraint "resync_t_pkey"/,
                $log_off), 'the copy fails on the existing rows');
ok(poll_query_until(2, $status, 'f'), 'the sync status of the table is failed');
psql_fails(2, "SELECT spock.table_wait_for_sync('$sub', 'resync_t')",
           qr/synchronization of table public\.resync_t failed on subscription $sub/,
           'table_wait_for_sync() raises an error for a failed copy');
is(scalar_query(2, "SELECT status FROM spock.sub_show_status('$sub')"),
   'replicating', 'the subscription itself keeps replicating');
is(scalar_query(2, "SELECT spock.sub_resync_table('$sub', 'resync_t')"), 't',
   'a failed table can be resynchronized again');
psql_ok(2, "SELECT spock.table_wait_for_sync('$sub', 'resync_t')",
        'the retry with truncate completes');
is(scalar_query(2, $status), 'r', 'the table is ready again');
is(scalar_query(2, "SELECT count(*) FROM resync_t"), '102',
   'the table holds the provider rows after the retry');

note('a read-only provider');
provider_only_row(103);
set_guc(1, 'spock.readonly', 'all');
is(scalar_query(1, "SHOW spock.readonly"), 'all', 'the provider is read-only');
is(scalar_query(2, "SELECT spock.sub_resync_table('$sub', 'resync_t')"), 't',
   'a resync from a read-only provider is accepted');
psql_ok(2, "SELECT spock.table_wait_for_sync('$sub', 'resync_t')",
        'the copy from the read-only provider completes');
is(scalar_query(2, "SELECT count(*) FROM resync_t"), '103',
   'the subscriber has the provider rows');
reset_guc(1, 'spock.readonly');

note('a read-only subscriber');
provider_only_row(104);
set_guc(2, 'spock.readonly', 'all');
is(scalar_query(2, "SHOW spock.readonly"), 'all', 'the subscriber is read-only');
psql_fails(2, "SELECT spock.sub_resync_table('$sub', 'resync_t')",
           qr/cannot resync table "public\.resync_t": subscriber is in read-only mode/,
           'a resync with truncate is refused on a read-only subscriber');
is(scalar_query(2, "SELECT count(*) FROM resync_t"), '103',
   'the table was not truncated');
psql_fails(2, "SELECT spock.sub_resync_table('$sub', 'resync_t', false)",
           qr/subscriber is in read-only mode/,
           'a resync without truncate is refused as well');
reset_guc(2, 'spock.readonly');
is(scalar_query(2, "SHOW spock.readonly"), 'off', 'the subscriber is writable again');
is(scalar_query(2, "SELECT spock.sub_resync_table('$sub', 'resync_t')"), 't',
   'the resync is accepted once the subscriber is writable');
psql_ok(2, "SELECT spock.table_wait_for_sync('$sub', 'resync_t')",
        'the copy completes');
is(scalar_query(2, "SELECT count(*) FROM resync_t"), '104',
   'the subscriber has the provider rows');

note('the catch-up transaction after the copy');
for my $round (1 .. 3) {
    # The provider is quiet, so the copy ends with the sync worker waiting
    # for the apply worker: 'w'.
    psql_or_bail(2, "SELECT spock.sub_resync_table('$sub', 'resync_t')");
    ok(poll_query_until(2, $status, 'w', 60),
       "round $round: the copy is done and waits for the apply worker");

    # This is the transaction the apply worker answers on, and the one the
    # sync worker is sent.
    psql_or_bail(1, "INSERT INTO resync_t VALUES (1000 + $round, $round)");
    ok(poll_query_until(2, $status, 'r', 60),
       "round $round: the table is ready again");
    ok(sync_nodes(1, 2), "round $round: the subscriber has applied what the provider wrote");
    is(scalar_query(2, "SELECT sub_enabled FROM spock.subscription"), 't',
       "round $round: the subscription is still enabled");
    is(scalar_query(2, "SELECT count(*) FROM spock.exception_log"), '0',
       "round $round: the transaction was not taken for one that had failed");
    is(scalar_query(2, "SELECT count(*) FROM resync_t"), 104 + $round,
       "round $round: the subscriber has the row written after the copy");
}

destroy_cluster('teardown');
done_testing();
