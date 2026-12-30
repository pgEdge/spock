#!/usr/bin/env perl
#
# 507_exception_classification.pl - which apply errors count as exceptions
#
# tier: daily
#
# The apply worker must enter exception handling only for an error that
# applying a change raised, and must handle every such error there.  Three
# cases, from a shared two-node cluster with exception_behaviour =
# sub_disable on the subscriber.  A schema mismatch ("unknown column name"
# for a provider-only column) is detected before row-level handling begins
# and used to escape it, crash-looping the worker; it must be logged and
# discarded under transdiscard while unrelated tables keep replicating.  A
# worker restart that lands mid-transaction (sub_alter_options() toggled
# under load) makes the provider retransmit the transaction; the marker
# handle_begin() left must not make the replacement treat that as a prior
# failure and disable a healthy subscription.  A provider stalled past
# spock.apply_idle_timeout raises a connection-class error, so the worker
# reconnects instead of disabling the subscription; this case needs the
# injection_points module and is skipped without it.

use strict;
use warnings;
use lib 't';
use Test::More;
use Time::HiRes qw(usleep);
use SpockTest qw(
    create_cluster destroy_cluster psql psql_or_bail scalar_query set_guc
    append_conf restart_node sub_create sync_nodes wait_for_exception_log
    wait_for_sub_status wait_for_row wait_for_table_count poll_query_until
    apply_worker_pid log_offset log_matches wait_for_log pg_bin node_port
    get_test_config
);

my $pkglibdir = `"@{[pg_bin()]}/pg_config" --pkglibdir`;
chomp $pkglibdir;
my $has_injection_points = -e "$pkglibdir/injection_points.so"
    || -e "$pkglibdir/injection_points.dylib";
my $skip_reason = "server not built with --enable-injection-points (no injection_points module in $pkglibdir)";

create_cluster(2, 'two-node cluster');
my $db_name = get_test_config()->{db_name};

# The provider needs injection_points preloaded for the stall case; that is
# a postmaster setting, so restart n1 before any subscription exists.
if ($has_injection_points) {
    append_conf(1, "shared_preload_libraries = 'spock, injection_points'");
    restart_node(1);
    psql_or_bail(1, "CREATE EXTENSION injection_points");
}

set_guc(2, 'spock.exception_behaviour', 'transdiscard');

# Tables for the schema-mismatch case, created with DDL replication off so
# the mismatch is only in the row images: mismatch has a column on the
# provider the subscriber lacks, control is identical on both.
psql_or_bail(1, q{
    SET spock.enable_ddl_replication = off;
    CREATE TABLE mismatch (a int PRIMARY KEY, b text, c text);
    CREATE TABLE control (a int PRIMARY KEY, b text);
    SELECT spock.repset_add_table('default', 'mismatch');
    SELECT spock.repset_add_table('default', 'control');
});
psql_or_bail(2, q{
    CREATE TABLE mismatch (a int PRIMARY KEY, b text);
    CREATE TABLE control (a int PRIMARY KEY, b text);
});

sub_create(2, 'sub_n1_n2', 1, sync_structure => 0, sync_data => 0);
psql_or_bail(1, "INSERT INTO control VALUES (1, 'baseline')");
ok(sync_nodes(1, 2), 'a clean transaction replicates');

note('a schema mismatch is an exception: logged and discarded, no crash loop');
my $off = log_offset(2);
my $worker = apply_worker_pid(2, 'sub_n1_n2');
psql_or_bail(1, "INSERT INTO mismatch VALUES (4, 'data4', 'data4')");
# The relation could not be mapped, so the row names no table and carries
# the generic missing-relation text; the server log names the column.
ok(wait_for_exception_log(2, "operation = 'INSERT' AND table_name = '' AND error_message = 'Spock can''t find relation'"),
    'the unknown-column transaction is logged as a relation that cannot be found');
ok(sync_nodes(1, 2), 'replication continues');
ok(wait_for_log(2, qr/unknown column name "c" in relation "public"\."mismatch"/, $off),
    'the server log names the real cause');
is(scalar_query(2, "SELECT count(*) FROM mismatch WHERE a = 4"), '0',
    'the row with the unknown column is not applied');
is(apply_worker_pid(2, 'sub_n1_n2'), $worker, 'the apply worker was not restarted');
psql_or_bail(1, "INSERT INTO control VALUES (100, 'after')");
ok(wait_for_row(2, 'control', 'a = 100'), 'an unrelated table keeps replicating');
# Every later change to the mismatched table keeps failing in the same way.
my $before = scalar_query(2, "SELECT count(*) FROM spock.exception_log");
psql_or_bail(1, "INSERT INTO mismatch VALUES (5, 'data5', 'data5')");
ok(poll_query_until(2, "SELECT count(*) > $before FROM spock.exception_log"),
    'a second unknown-column transaction is logged and discarded as well');
psql_or_bail(1, "INSERT INTO control VALUES (101, 'after_second')");
ok(wait_for_row(2, 'control', 'a = 101'), 'the unrelated table still replicates');
is(log_matches(2, qr/error during exception handling/, $off), 0,
    'no retry-loop signature in the server log');
ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating'), 'subscription stays replicating');

note('a worker restart mid-transaction is not an exception');
set_guc(2, 'spock.exception_behaviour', 'sub_disable');
psql_or_bail(2, "TRUNCATE spock.exception_log");
psql_or_bail(1, q{
    CREATE TABLE midtxn (id bigint PRIMARY KEY, val text);
    CREATE SEQUENCE midtxn_id_seq;
});
ok(sync_nodes(1, 2), 'the load table replicates to the subscriber');

# A procedure commits inside its loop, so one connection produces a stream
# of separately committed multi-row transactions wide enough for a worker
# restart to land in the middle of one.  The sleep throttles the volume.
psql_or_bail(1, q{
    CREATE PROCEDURE midtxn_load(n_batches int, batch_rows int)
    LANGUAGE plpgsql AS $$
    DECLARE i int;
    BEGIN
        FOR i IN 1..n_batches LOOP
            INSERT INTO midtxn
                SELECT nextval('midtxn_id_seq'), 'x' || g FROM generate_series(1, batch_rows) g;
            COMMIT;
            PERFORM pg_sleep(0.02);
        END LOOP;
    END $$;
});

my $writer = fork();
die "fork() failed: $!" unless defined $writer;
if ($writer == 0) {
    open STDOUT, '>', '/dev/null';
    open STDERR, '>', '/dev/null';
    exec(pg_bin() . '/psql', '-X', '-p', node_port(1), '-d', $db_name,
         '-c', 'CALL midtxn_load(100000, 500)') or exit(127);
}

# Restart the apply worker repeatedly under load by toggling apply_delay.
for my $i (1 .. 40) {
    psql_or_bail(2, q{SELECT spock.sub_alter_options('sub_n1_n2', '{"apply_delay": "1 millisecond"}'::jsonb)});
    usleep(150_000);
    psql_or_bail(2, q{SELECT spock.sub_alter_options('sub_n1_n2', '{"apply_delay": "0"}'::jsonb)});
    usleep(150_000);
}

# Stop the writer at the server: a backend inside one long CALL does not
# notice a dropped client, so terminate it and wait until it is gone.
psql_or_bail(1, "SELECT pg_terminate_backend(pid) FROM pg_stat_activity " .
                "WHERE query LIKE 'CALL midtxn_load%' AND pid <> pg_backend_pid()");
ok(poll_query_until(1, "SELECT count(*) = 0 FROM pg_stat_activity WHERE query LIKE 'CALL midtxn_load%'"),
    'the load generator stopped');
kill('TERM', $writer);
waitpid($writer, 0);

ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating', 60),
    'subscription is replicating after repeated mid-load worker restarts');
is(scalar_query(2, "SELECT sub_enabled FROM spock.subscription WHERE sub_name = 'sub_n1_n2'"),
   't', 'the sub_disable subscription stays enabled');
my $rows = scalar_query(1, "SELECT count(*) FROM midtxn");
ok(wait_for_table_count(2, 'midtxn', $rows, 120), "all $rows rows arrive: none lost or discarded");
is(scalar_query(2, "SELECT count(*) FROM spock.exception_log"), '0', 'nothing was logged as an exception');

note('a provider stalled past apply_idle_timeout is a reconnect, not an exception');
SKIP: {
    skip $skip_reason, 7 unless $has_injection_points;

    # The provider sends keepalives every wal_sender_timeout / 2, so a 3 s
    # idle timeout fires whenever the provider is quiet for 3 s; it is set
    # for this case only.
    set_guc(2, 'spock.apply_idle_timeout', 3);
    psql_or_bail(1, "CREATE TABLE stalled (id int PRIMARY KEY, val text)");
    ok(sync_nodes(1, 2), 'the stall table replicates');
    my $worker_before = apply_worker_pid(2, 'sub_n1_n2');

    psql_or_bail(1, "SELECT injection_points_attach('spock-output-txn-stall', 'wait')");
    psql_or_bail(1, q{
        BEGIN;
        INSERT INTO stalled VALUES (1, 'before');
        INSERT INTO stalled VALUES (2, 'stalled-here');
        INSERT INTO stalled VALUES (3, 'after');
        COMMIT;
    });
    ok(poll_query_until(1,
           "SELECT count(*) >= 1 FROM pg_stat_activity WHERE backend_type = 'walsender' " .
           "AND wait_event = 'spock-output-txn-stall'"),
       'the walsender hit the mid-transaction stall point');

    # apply_idle_timeout is 3 s and the respawn is paced by
    # restart_delay_default, so watch well past that.  A reconnect right
    # after the exit typically fails at once with "replication slot is
    # active" and the worker dies again in milliseconds, so a pid that is
    # empty or different both prove the original worker is gone.
    my ($restarted, $disabled) = (0, 0);
    for (1 .. 200) {
        if (scalar_query(2, "SELECT sub_enabled FROM spock.subscription WHERE sub_name = 'sub_n1_n2'") eq 'f') {
            $disabled = 1;
            last;
        }
        my $now = scalar_query(2,
            "SELECT string_agg(pid::text, ',') FROM pg_stat_activity WHERE application_name LIKE 'spock apply %'");
        if ($now ne $worker_before) {
            $restarted = 1;
            last;
        }
        usleep(100_000);
    }
    ok($restarted, 'the apply worker restarted through the idle-timeout reconnect path');
    ok(!$disabled, 'the subscription stays enabled while the provider is stalled');

    # Best effort: nothing waits on the point if the subscription was
    # disabled before decoding reached it.
    psql(1, "SELECT injection_points_wakeup('spock-output-txn-stall')");
    psql(1, "SELECT injection_points_detach('spock-output-txn-stall')");

    ok(wait_for_table_count(2, 'stalled', 3, 60),
        'the stalled transaction applies in full once released');
    ok(wait_for_sub_status(2, 'sub_n1_n2', 'replicating'), 'subscription returns to replicating');
    is(scalar_query(2, "SELECT count(*) FROM spock.exception_log"), '0',
        'nothing was logged as an exception for the reconnect');
}

destroy_cluster('teardown');
done_testing();
