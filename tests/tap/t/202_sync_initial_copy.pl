#!/usr/bin/env perl
#
# 202_sync_initial_copy.pl - initial structure and data copy of a subscription
#
# tier: pr
#
# A new subscription copies the provider's structure with pg_dump and
# pg_restore and the data of the tables in its replication sets from a
# snapshot of its slot, then enters normal replication.  The test drives
# the four combinations of synchronize_structure and synchronize_data
# against one provider and asserts the sync kind and status that
# spock.local_sync_status, sub_show_status() and sub_show_table() report,
# what reaches the subscriber (tables, rows, indexes, constraints, no rows
# for a table outside the subscribed sets) and that sub_wait_for_sync() and
# table_wait_for_sync() return once the copy is done.  Then the failures:
# sub_wait_for_sync() while another session drops the subscription must
# report that it no longer exists instead of crashing the backend (it used
# to pass a NULL status row to pfree()), and a pg_dump or pg_restore that
# fails must be reported with the child's exit status, leave the child's
# own message in the log and end with the subscription disabled.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster sub_create sub_drop
                 psql_or_bail psql_ok psql_fails scalar_query sync_nodes
                 poll_query_until wait_for_sub_status log_offset log_since
                 wait_for_log set_guc reset_guc scratch_dir
                 psql_background psql_background_wait);

# The patterns below match English messages from the server, pg_dump and
# pg_restore.  The servers and the tools they start inherit this locale.
$ENV{LC_ALL} = 'C';

create_cluster(2, 'two-node cluster');

# The provider's schema: a table with rows, an index and a constraint in the
# default set, and a table taken out of every set.
psql_or_bail(1, "CREATE TABLE copied (id int PRIMARY KEY, v text NOT NULL)");
psql_or_bail(1, "INSERT INTO copied SELECT g, 'row ' || g FROM generate_series(1, 100) g");
psql_or_bail(1, "CREATE INDEX copied_v_idx ON copied (v)");
psql_or_bail(1, "ALTER TABLE copied ADD CONSTRAINT copied_v_chk CHECK (v <> '')");
psql_or_bail(1, "CREATE TABLE outside (id int PRIMARY KEY)");
psql_or_bail(1, "SELECT spock.repset_remove_table('default', 'outside')");
psql_or_bail(1, "INSERT INTO outside SELECT generate_series(1, 5)");

my $sub = 'sub_n2_n1';
my $sub_status = "SELECT sync_kind::text || ':' || sync_status::text FROM spock.local_sync_status " .
                 "WHERE sync_relname IS NULL";
my $table_rows = "SELECT count(*) FROM spock.local_sync_status WHERE sync_relname IS NOT NULL";

note('neither structure nor data');
sub_create(2, $sub, 1, repsets => ['default'], sync_structure => 0, sync_data => 0);
is(scalar_query(2, $sub_status), 'i:r', 'the subscription sync is of kind init and ready');
is(scalar_query(2, $table_rows), '0', 'no table has a sync status');
is(scalar_query(2, "SELECT count(*) FROM pg_class WHERE relname IN ('copied', 'outside')"),
   '0', 'nothing was copied');
psql_ok(2, "SELECT spock.sub_wait_for_sync('$sub')",
        'sub_wait_for_sync() returns for a subscription that is ready');
sub_drop(2, $sub);

note('structure only');
sub_create(2, $sub, 1, repsets => ['default'], sync_structure => 1, sync_data => 0);
is(scalar_query(2, $sub_status), 's:r', 'the subscription sync is of kind structure and ready');
is(scalar_query(2, "SELECT count(*) FROM pg_class WHERE relname IN ('copied', 'outside')"),
   '2', 'the structure of every table was restored, in or out of the sets');
is(scalar_query(2, "SELECT count(*) FROM copied"), '0', 'no rows were copied');
is(scalar_query(2, "SELECT count(*) FROM pg_indexes WHERE indexname = 'copied_v_idx'"),
   '1', 'the index was restored');
is(scalar_query(2, "SELECT count(*) FROM pg_constraint WHERE conname = 'copied_v_chk'"),
   '1', 'the check constraint was restored');
is(scalar_query(2, $table_rows), '0', 'no table has a sync status without a data copy');
sub_drop(2, $sub);

note('data only');
sub_create(2, $sub, 1, repsets => ['default'], sync_structure => 0, sync_data => 1);
is(scalar_query(2, $sub_status), 'd:r', 'the subscription sync is of kind data and ready');
is(scalar_query(2, "SELECT count(*) FROM copied"), '100', 'the rows of the table in the set were copied');
is(scalar_query(2, "SELECT count(*) FROM outside"), '0', 'the table outside the set got no rows');
is(scalar_query(2, "SELECT sync_kind::text || ':' || sync_status::text || ':' || (sync_statuslsn <> '0/0') " .
                   "FROM spock.local_sync_status WHERE sync_relname = 'copied'"),
   'f:r:true', 'the copied table has a ready sync status with the LSN of the copy');
is(scalar_query(2, "SELECT count(*) FROM spock.local_sync_status WHERE sync_relname = 'outside'"),
   '0', 'the table outside the set has no sync status');
is(scalar_query(2, "SELECT status FROM spock.sub_show_table('$sub', 'copied')"),
   'replicating', 'sub_show_table() reports the table as replicating');
is(scalar_query(2, "SELECT status FROM spock.sub_show_status('$sub')"),
   'replicating', 'sub_show_status() reports the subscription as replicating');
psql_ok(2, "SELECT spock.table_wait_for_sync('$sub', 'copied')",
        'table_wait_for_sync() returns for a table that is ready');
sub_drop(2, $sub);

note('structure and data');
psql_or_bail(2, "DROP TABLE copied, outside");
sub_create(2, $sub, 1, repsets => ['default'], sync_structure => 1, sync_data => 1);
is(scalar_query(2, $sub_status), 'f:r', 'the subscription sync is of kind full and ready');
is(scalar_query(2, "SELECT count(*) FROM copied"), '100', 'the rows were copied');
is(scalar_query(2, "SELECT count(*) FROM pg_indexes WHERE indexname = 'copied_v_idx'"),
   '1', 'the index was restored after_copy');
is(scalar_query(2, "SELECT count(*) FROM outside"), '0', 'the table outside the set is empty');
psql_or_bail(1, "INSERT INTO copied VALUES (101, 'after_copy')");
ok(sync_nodes(1, 2), 'the subscriber applies what follows the copy');
is(scalar_query(2, "SELECT v FROM copied WHERE id = 101"), 'after_copy',
   'a row written after_copy replicates');

note('sub_wait_for_sync() while the subscription is dropped');
# Put the subscription back into "initializing" so the next wait blocks, the
# way it would for a subscription whose initial sync is stuck.
psql_or_bail(2, "UPDATE spock.local_sync_status SET sync_status = 'i' " .
                "WHERE sync_relname IS NULL");
my $log_off = log_offset(2);
my $waiter = psql_background(2, "SELECT spock.sub_wait_for_sync('$sub')");
ok(poll_query_until(2,
    "SELECT count(*) FROM pg_stat_activity WHERE state = 'active' " .
    "AND query LIKE 'SELECT spock.sub_wait_for_sync%' AND pid <> pg_backend_pid()",
    '1'), 'the wait blocks while the subscription is not ready');
sub_drop(2, $sub);
my ($rc, $out, $err) = psql_background_wait($waiter);
isnt($rc, 0, 'the wait ends with an error, not a result');
like($err, qr/subscription "$sub" does not exist/,
     'the wait is told the subscription no longer exists');
unlike($err, qr/server closed the connection unexpectedly/,
       'the waiting connection was not lost');
unlike(log_since(2, $log_off),
       qr/signal 11|Segmentation fault|terminating any other active server processes/,
       'no backend crashed and no crash recovery ran');
is(scalar_query(2, "SELECT count(*) FROM spock.subscription"), '0',
   'the subscription is gone');

note('pg_dump cannot write its file');
psql_or_bail(2, "DROP TABLE copied, outside");
my $missing_dir = scratch_dir('dumps') . "/no_such_directory";
set_guc(2, 'spock.temp_directory', $missing_dir);
$log_off = log_offset(2);
sub_create(2, $sub, 1, repsets => ['default'], sync_structure => 1, sync_data => 1,
           wait => 0);
ok(wait_for_log(2,
        qr/could not execute pg_dump \(".*pg_dump"\): child process exited with exit code 1/,
        $log_off, 60),
   'the pg_dump failure reports how the child exited');
ok(wait_for_log(2,
        qr/pg_dump: error: could not open output file ".*no_such_directory.*": No such file or directory/,
        $log_off, 10),
   'the log names the actual pg_dump error');
ok(wait_for_sub_status(2, $sub, 'disabled', 60),
   'a failed structure sync ends with the subscription disabled');
is(scalar_query(2, "SELECT count(*) FROM pg_class WHERE relname = 'copied'"),
   '0', 'nothing was restored');

# A failed structure sync is not retried: set up again.
sub_drop(2, $sub);
reset_guc(2, 'spock.temp_directory');
sub_create(2, $sub, 1, repsets => ['default'], sync_structure => 1, sync_data => 1);
is(scalar_query(2, "SELECT count(*) FROM copied"), '101',
   'the structure and data are copied once pg_dump can write its file');

note('pg_restore fails on an existing table');
sub_drop(2, $sub);
$log_off = log_offset(2);
sub_create(2, $sub, 1, repsets => ['default'], sync_structure => 1, sync_data => 1,
           wait => 0);
ok(wait_for_log(2,
        qr/could not execute pg_restore \(".*pg_restore"\): child process exited with exit code 1/,
        $log_off, 60),
   'the pg_restore failure reports how the child exited');
ok(wait_for_log(2,
        qr/pg_restore: error: could not execute query: ERROR:  relation "copied" already exists/,
        $log_off, 10),
   'the log names the actual pg_restore error');
ok(wait_for_sub_status(2, $sub, 'disabled', 60),
   'the subscription is disabled after the failed restore');
is(scalar_query(2, "SELECT count(*) FROM copied"), '101',
   'the existing table keeps its rows');
sub_drop(2, $sub);

destroy_cluster('teardown');
done_testing();
