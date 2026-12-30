#!/usr/bin/env perl
#
# 500_exception_row_capture.pl - what a spock.exception_log row records
#
# tier: pr
#
# Every operation the apply worker cannot apply is captured as a row of
# spock.exception_log.  This test fails one INSERT, UPDATE, DELETE, TRUNCATE
# and replicated DDL statement on the subscriber (unique and check
# constraints, triggers and a table that exist only there) under
# exception_behaviour = discard, and asserts the captured row: operation,
# schema and table, the remote new and old tuples, the local tuple with its
# origin and commit timestamp, the error message with its SQLSTATE, the
# provider's xid and commit timestamp, the DDL statement and user, and the
# command counter order.  The exception_status tables, which only ACE
# writes, stay empty.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(
    create_cluster destroy_cluster psql psql_or_bail scalar_query query_rows
    set_guc sub_create sync_nodes wait_for_exception_log wait_for_sub_status
    get_test_config
);

create_cluster(2, 'two-node cluster');

my $db_user = get_test_config()->{db_user};

# The subscriber adds a CHECK constraint, a row that collides on the unique
# column, and triggers that fail one DELETE and one TRUNCATE.
psql_or_bail(1, q{
    SET spock.enable_ddl_replication = off;
    CREATE TABLE capture (id int PRIMARY KEY, name text UNIQUE, v int);
    SELECT spock.repset_add_table('default', 'capture');
    INSERT INTO capture VALUES (1, 'one', 1), (2, 'two', 2), (3, 'three', 3);
});
psql_or_bail(2, q{
    CREATE TABLE capture (id int PRIMARY KEY, name text UNIQUE, v int CHECK (v < 100));
    INSERT INTO capture VALUES (1, 'one', 1), (2, 'two', 2), (3, 'three', 3);
    INSERT INTO capture VALUES (99, 'taken', 9);
    CREATE FUNCTION capture_guard() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
        IF TG_OP = 'TRUNCATE' THEN
            RAISE EXCEPTION 'truncate refused by subscriber';
        END IF;
        IF OLD.id = 3 THEN
            RAISE EXCEPTION 'delete of row % refused by subscriber', OLD.id;
        END IF;
        RETURN OLD;
    END $$;
    CREATE TRIGGER capture_delete_guard BEFORE DELETE ON capture
        FOR EACH ROW EXECUTE FUNCTION capture_guard();
    CREATE TRIGGER capture_truncate_guard BEFORE TRUNCATE ON capture
        FOR EACH STATEMENT EXECUTE FUNCTION capture_guard();
    ALTER TABLE capture ENABLE ALWAYS TRIGGER capture_delete_guard;
    ALTER TABLE capture ENABLE ALWAYS TRIGGER capture_truncate_guard;
});

set_guc(2, 'spock.exception_behaviour', 'discard');
set_guc(2, 'spock.exception_logging', 'all');
sub_create(2, 'sub_n1_n2', 1, sync_structure => 0, sync_data => 0);

# A transaction that applies cleanly before the first failure.
psql_or_bail(1, "INSERT INTO capture VALUES (4, 'four', 4)");
ok(sync_nodes(1, 2), 'a clean transaction replicates before any exception');

my $origin = scalar_query(2,
    "SELECT sub_origin FROM spock.subscription WHERE sub_name = 'sub_n1_n2'");
my $local_node = scalar_query(2, "SELECT node_id FROM spock.local_node");

# Value of attribute $att in a captured tuple (jsonb array of
# {attname, atttype, value} objects).
sub tuple_value {
    my ($column, $where, $att) = @_;
    return scalar_query(2,
        "SELECT e->>'value' FROM spock.exception_log, " .
        "jsonb_array_elements($column) e WHERE $where AND e->>'attname' = '$att'");
}

# Text fields keep their inner whitespace: psql() rather than scalar_query().
sub text_query {
    my ($node, $sql) = @_;
    my ($rc, $out) = psql($node, $sql);
    $out =~ s/^\s+|\s+$//g;
    return $out;
}

sub exception_field {
    my ($field, $where) = @_;
    return text_query(2, "SELECT $field FROM spock.exception_log WHERE $where");
}

note('exception log and status tables start empty');
is(scalar_query(2, "SELECT count(*) FROM spock.exception_log"), '0',
    'exception_log is empty before the first exception');
is(scalar_query(2,
       "SELECT count(*) FROM spock.exception_status s, spock.exception_status_detail d"),
   '0', 'exception_status and exception_status_detail are empty');

note('INSERT that collides with a local row on a unique column');
my $insert_xid = scalar_query(1,
    "BEGIN; INSERT INTO capture VALUES (10, 'taken', 10); " .
    "SELECT pg_current_xact_id(); COMMIT");
ok(wait_for_exception_log(2, "operation = 'INSERT'"),
    'failed INSERT is captured');
ok(sync_nodes(1, 2), 'replication continues after the discarded INSERT');
my $ins = "operation = 'INSERT'";
is(exception_field('table_schema', $ins), 'public', 'INSERT row names the schema');
is(exception_field('table_name', $ins), 'capture', 'INSERT row names the table');
is(tuple_value('remote_new_tup', $ins, 'id'), '10',
    'INSERT row captures the remote new tuple');
is(exception_field('remote_old_tup IS NULL', $ins), 't',
    'INSERT row has no remote old tuple');
is(tuple_value('local_tup', $ins, 'id'), '99',
    'INSERT row captures the local row it collided with');
is(exception_field('local_origin', $ins), $local_node,
    'local tuple origin is the local node');
is(exception_field(
       "local_commit_ts = (SELECT pg_xact_commit_timestamp(xmin) FROM capture WHERE id = 99)",
       $ins), 't',
    'local tuple commit timestamp is the commit timestamp of the local row');
like(exception_field('error_message', $ins),
     qr/^\[SQLSTATE 23505\] duplicate key value/,
     'error message carries the SQLSTATE and the server error');
is(exception_field('remote_origin', $ins), $origin,
    'remote_origin is the provider node');
is(exception_field('remote_xid', $ins), $insert_xid,
    'remote_xid is the xid of the provider transaction');
my $provider_ts = text_query(1,
    "SELECT pg_xact_commit_timestamp('$insert_xid'::xid8::xid)");
is(exception_field("remote_commit_ts = '$provider_ts'::timestamptz", $ins), 't',
    'remote_commit_ts matches the provider commit timestamp');
is(scalar_query(2, "SELECT count(*) FROM capture WHERE id = 10"), '0',
    'the failed INSERT was not applied');

note('UPDATE that violates a subscriber-only check constraint');
# Changing the key makes the provider send the old tuple as well.
psql_or_bail(1, "UPDATE capture SET id = 11, v = 500 WHERE id = 1");
ok(wait_for_exception_log(2, "operation = 'UPDATE'"), 'failed UPDATE is captured');
ok(sync_nodes(1, 2), 'replication continues after the discarded UPDATE');
my $upd = "operation = 'UPDATE'";
is(tuple_value('remote_new_tup', $upd, 'v'), '500',
    'UPDATE row captures the remote new tuple');
is(tuple_value('remote_old_tup', $upd, 'id'), '1',
    'UPDATE row captures the remote old tuple when the key changes');
is(tuple_value('local_tup', $upd, 'id'), '1',
    'UPDATE row captures the local tuple that was found');
like(exception_field('error_message', $upd), qr/^\[SQLSTATE 23514\] .*check constraint/,
     'UPDATE error message names the check constraint violation');
is(scalar_query(2, "SELECT v FROM capture WHERE id = 1"), '1',
    'the failed UPDATE was not applied');

note('DELETE refused by a subscriber-only trigger');
psql_or_bail(1, "DELETE FROM capture WHERE id = 3");
ok(wait_for_exception_log(2, "operation = 'DELETE'"), 'failed DELETE is captured');
ok(sync_nodes(1, 2), 'replication continues after the discarded DELETE');
my $del = "operation = 'DELETE'";
is(tuple_value('remote_old_tup', $del, 'id'), '3',
    'DELETE row captures the remote old tuple');
is(exception_field('remote_new_tup IS NULL', $del), 't',
    'DELETE row has no remote new tuple');
is(tuple_value('local_tup', $del, 'id'), '3',
    'DELETE row captures the local tuple that was found');
like(exception_field('error_message', $del), qr/delete of row 3 refused/,
     'DELETE error message is the trigger error');
is(scalar_query(2, "SELECT count(*) FROM capture WHERE id = 3"), '1',
    'the failed DELETE was not applied');

note('TRUNCATE refused by a subscriber-only trigger');
psql_or_bail(1, "TRUNCATE capture");
ok(wait_for_exception_log(2, "operation = 'TRUNCATE'"), 'failed TRUNCATE is captured');
ok(sync_nodes(1, 2), 'replication continues after the discarded TRUNCATE');
like(exception_field('error_message', "operation = 'TRUNCATE'"),
     qr/truncate refused by subscriber/, 'TRUNCATE error message is the trigger error');
is(scalar_query(2, "SELECT count(*) FROM capture"), '5',
    'the failed TRUNCATE left the subscriber rows in place');

note('replicated DDL that fails on the subscriber');
psql_or_bail(2, "CREATE TABLE ddl_clash (x int)");
psql_or_bail(1, "SELECT spock.replicate_ddl('CREATE TABLE public.ddl_clash (x int)')");
ok(wait_for_exception_log(2, "operation = 'DDL'"), 'failed DDL is captured');
ok(sync_nodes(1, 2), 'replication continues after the discarded DDL');
my $ddl = "operation = 'DDL'";
like(exception_field('ddl_statement', $ddl), qr/CREATE TABLE public\.ddl_clash/,
     'DDL row records the statement');
is(exception_field('ddl_user', $ddl), $db_user, 'DDL row records the user');
is(exception_field('table_name IS NULL AND remote_new_tup IS NULL', $ddl), 't',
    'DDL row has no table or tuples');
like(exception_field('error_message', $ddl), qr/^\[SQLSTATE 42P07\] relation "ddl_clash" already exists/,
     'DDL error message is the server error');

note('command counters order the captured rows');
my @counters = map { $_->[0] } query_rows(2,
    "SELECT command_counter FROM spock.exception_log ORDER BY retry_errored_at");
my $increasing = 1;
for my $i (1 .. $#counters) {
    $increasing = 0 unless $counters[$i] > $counters[$i - 1];
}
ok($increasing, 'command_counter increases in the order the exceptions were logged');
is(scalar_query(2,
       "SELECT count(DISTINCT (remote_origin, remote_commit_ts, command_counter, retry_errored_at)) " .
       "FROM spock.exception_log"),
   scalar_query(2, "SELECT count(*) FROM spock.exception_log"),
   'every captured row has a distinct primary key');

is(scalar_query(2,
       "SELECT count(*) FROM spock.exception_status s, spock.exception_status_detail d"),
   '0', 'exception_status tables are still empty: spock never writes them');
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating'),
    'subscription is still replicating after every discarded operation');

destroy_cluster('teardown');
done_testing();
