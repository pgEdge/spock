#!/usr/bin/env perl
#
# 503_exception_discard_truncate.pl - discard of a TRUNCATE that cannot be applied
#
# tier: pr
#
# Under exception_behaviour = discard a replicated TRUNCATE of a table that
# does not exist on the subscriber is discarded and logged like a failed row
# change, while the INSERT, UPDATE and DELETE of the same transaction are
# applied and the apply worker keeps running.  Before the fix this test
# guards, the "Spock can't find relation" error escaped handle_truncate()
# and was rethrown on every retry, so the whole transaction never applied
# and the stream wedged in a worker restart loop.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(
    create_cluster destroy_cluster psql_or_bail scalar_query set_guc
    sub_create sync_nodes wait_for_exception_log wait_for_sub_status
    apply_worker_pid log_offset log_matches
);

create_cluster(2, 'two-node cluster');

# t_data carries the row changes; t_trunc is the TRUNCATE target.  Both are
# in the 'default' set, which replicates TRUNCATE (default_insert_only
# does not).
psql_or_bail(1, q{
    SET spock.enable_ddl_replication = off;
    CREATE TABLE t_data (id int PRIMARY KEY, val text);
    CREATE TABLE t_trunc (id int PRIMARY KEY, val text);
    SELECT spock.repset_add_table('default', 't_data');
    SELECT spock.repset_add_table('default', 't_trunc');
});
psql_or_bail(2, q{
    CREATE TABLE t_data (id int PRIMARY KEY, val text);
    CREATE TABLE t_trunc (id int PRIMARY KEY, val text);
});

set_guc(2, 'spock.exception_behaviour', 'discard');
set_guc(2, 'spock.exception_logging', 'all');
sub_create(2, 'sub_n1_n2', 1, sync_structure => 0, sync_data => 0);

note('TRUNCATE replicates while the table exists on both nodes');
psql_or_bail(1, "INSERT INTO t_trunc VALUES (1, 'gone'), (2, 'gone')");
psql_or_bail(1, "INSERT INTO t_data VALUES (10, 'to_update'), (20, 'to_delete')");
ok(sync_nodes(1, 2), 'seed rows replicate');
is(scalar_query(2, "SELECT count(*) FROM t_trunc"), '2', 'seed rows are on the subscriber');
psql_or_bail(1, "TRUNCATE t_trunc");
ok(sync_nodes(1, 2), 'TRUNCATE replicates');
is(scalar_query(2, "SELECT count(*) FROM t_trunc"), '0', 'TRUNCATE emptied the subscriber table');
psql_or_bail(1, "INSERT INTO t_trunc VALUES (1, 'survivor')");
ok(sync_nodes(1, 2), 'a row inserted after the TRUNCATE replicates');

note('TRUNCATE of a table the subscriber no longer has is discarded');
psql_or_bail(2, "TRUNCATE spock.exception_log");
psql_or_bail(2, "DROP TABLE t_trunc CASCADE");
my $worker = apply_worker_pid(2, 'sub_n1_n2');
my $off = log_offset(2);

psql_or_bail(1, q{
    BEGIN;
    INSERT INTO t_data VALUES (1, 'inserted');
    UPDATE t_data SET val = 'updated' WHERE id = 10;
    DELETE FROM t_data WHERE id = 20;
    TRUNCATE t_trunc;
    COMMIT;
});
ok(wait_for_exception_log(2, "operation = 'TRUNCATE'"),
    'the discarded TRUNCATE is recorded in exception_log');
ok(sync_nodes(1, 2), 'replication continues past the discarded TRUNCATE');
like(scalar_query(2, "SELECT error_message FROM spock.exception_log WHERE operation = 'TRUNCATE'"),
     qr/can'tfindrelation/, 'the TRUNCATE row carries the missing-relation error');
is(scalar_query(2, "SELECT count(*) FROM spock.exception_log"), '1',
    'only the TRUNCATE is logged');
is(scalar_query(2, "SELECT val FROM t_data WHERE id = 1"), 'inserted',
    'the INSERT of the same transaction is applied');
is(scalar_query(2, "SELECT val FROM t_data WHERE id = 10"), 'updated',
    'the UPDATE of the same transaction is applied');
is(scalar_query(2, "SELECT count(*) FROM t_data WHERE id = 20"), '0',
    'the DELETE of the same transaction is applied');

note('the apply worker survives');
is(apply_worker_pid(2, 'sub_n1_n2'), $worker, 'the apply worker was not restarted');
is(log_matches(2, qr/error during exception handling/, $off), 0,
    'the server log has no retry loop');
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating'),
    'subscription is still replicating');
psql_or_bail(1, "INSERT INTO t_data VALUES (2, 'after')");
ok(sync_nodes(1, 2) && scalar_query(2, "SELECT val FROM t_data WHERE id = 2") eq 'after',
    'a later transaction still flows end to end');

destroy_cluster('teardown');
done_testing();
