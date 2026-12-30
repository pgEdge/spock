#!/usr/bin/env perl
#
# 303_apply_change_logging.pl - spock.apply_change_logging and spock.log_verbosity
#
# tier: pr
#
# spock.apply_change_logging makes the apply worker write one JSON record
# per applied change to the server log: none (default), key_only (action,
# schema, table, pk, origin, commit_ts) or verbose (also the old and new
# row).  DDL applied through the queue is logged in both modes.
# spock.log_verbosity promotes spock's own DEBUG1/DEBUG2 messages to LOG.
# The test checks the GUCs, then every mode on a table whose layout matches
# the provider's, then tables whose physical layout differs from the
# provider's (reordered columns, a dropped column, a type swapped with its
# neighbour): the JSON must be built from the local attribute positions
# that spock_read_tuple() fills, not from the remote column order.  Reading
# the wrong slot logs the wrong value, a null pk, a pointer printed as an
# integer or, for a text read from an int4 slot, a crash of the worker.
# The data itself is applied correctly throughout, so a failure here is a
# change-log fault, not a replication one.

use strict;
use warnings;
use lib 't';
use Test::More;
use Time::HiRes qw(usleep);
use SpockTest qw(
    create_cluster destroy_cluster
    psql psql_or_bail scalar_query sub_create set_guc reset_guc
    wait_for_sub_status log_offset log_since poll_query_until
    restart_apply_worker
);

create_cluster(2, 'provider and subscriber cluster');

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# ALTER SYSTEM + reload is how a PGC_SUSET GUC reaches the apply worker, a
# separate backend; the worker reads the new value at its next SIGHUP check.
# Restarting it makes the moment deterministic.
sub set_change_logging {
    my ($mode) = @_;
    set_guc(2, 'spock.apply_change_logging', $mode);
    restart_apply_worker(2, 'cl_sub');
    wait_for_sub_status(2, 'cl_sub', 'replicating', 60)
        or BAIL_OUT("cl_sub not replicating after switching to $mode");
}

# The last "spock apply change" line since $offset that matches $re, or
# undef.  The last rather than the first: after a crash the apply worker
# replays from its origin LSN and can re-emit earlier records, and the
# freshest line is the one that reflects the current code path.
sub change_line {
    my ($node_num, $offset, $re) = @_;
    my $found;
    for my $l (split /\n/, log_since($node_num, $offset)) {
        next unless index($l, 'spock apply change:') >= 0;
        $found = $l if $l =~ $re;
    }
    return $found;
}

sub wait_for_change_line {
    my ($node_num, $offset, $re, $timeout) = @_;
    $timeout //= 30;
    for (1 .. $timeout * 10) {
        my $l = change_line($node_num, $offset, $re);
        return $l if $l;
        usleep(100_000);
    }
    return undef;
}

# ---------------------------------------------------------------------------
# Schema.  DDL replication is off for these CREATEs so the two nodes can
# disagree about column order, which is the point of the later cases.
# cl_same has the same layout on both nodes.
# ---------------------------------------------------------------------------
psql_or_bail(1, q{
    SET spock.enable_ddl_replication = off;
    CREATE TABLE cl_same    (id int PRIMARY KEY, name text);
    CREATE TABLE cl_reorder (id int PRIMARY KEY, a int, b int);
    CREATE TABLE cl_dropped (id int PRIMARY KEY, a text, b int);
    CREATE TABLE cl_crash   (id int PRIMARY KEY, a text, b int);
    CREATE TABLE cl_control (id int PRIMARY KEY, v text);
    SELECT spock.repset_add_table('default', t)
      FROM unnest(ARRAY['cl_same', 'cl_reorder', 'cl_dropped', 'cl_crash', 'cl_control']) t;
});
psql_or_bail(2, q{
    SET spock.enable_ddl_replication = off;
    CREATE TABLE cl_same    (id int PRIMARY KEY, name text);
    -- same types, reversed order
    CREATE TABLE cl_reorder (b int, a int, id int PRIMARY KEY);
    -- same order, but with a hole punched in the middle
    CREATE TABLE cl_dropped (id int PRIMARY KEY, x int, a text, b int);
    ALTER TABLE cl_dropped DROP COLUMN x;
    -- int4 where the remote has text, and text where the remote has int4
    CREATE TABLE cl_crash   (id int PRIMARY KEY, b int, a text);
    CREATE TABLE cl_control (id int PRIMARY KEY, v text);
});

# No structure or data sync: a sync would replace the subscriber's tables
# with the provider's layout.
sub_create(2, 'cl_sub', 1, repsets => ['default', 'default_insert_only', 'ddl_sql'],
           sync_structure => 0, sync_data => 0);

psql_or_bail(1, "INSERT INTO cl_control VALUES (1, 'baseline')");
ok(poll_query_until(2, 'SELECT count(*) = 1 FROM cl_control WHERE id = 1'),
   'a row replicates before change logging is touched');

# ---------------------------------------------------------------------------
note('GUC defaults and accepted values');
# ---------------------------------------------------------------------------
is(scalar_query(2, "SHOW spock.log_verbosity"), 'normal', 'spock.log_verbosity defaults to normal');
is(scalar_query(2, "SHOW spock.apply_change_logging"), 'none', 'spock.apply_change_logging defaults to none');

# SET is session-local, so set_config() both applies the value and returns
# its canonical form in the same session.
is(scalar_query(2, "SELECT set_config('spock.log_verbosity', 'debug1', false)"), 'debug1',
   'spock.log_verbosity accepts debug1');
is(scalar_query(2, "SELECT set_config('spock.log_verbosity', 'debug2', false)"), 'debug2',
   'spock.log_verbosity accepts debug2');
is(scalar_query(2, "SELECT set_config('spock.apply_change_logging', 'key_only', false)"), 'key_only',
   'spock.apply_change_logging accepts key_only');
is(scalar_query(2, "SELECT set_config('spock.apply_change_logging', 'verbose', false)"), 'verbose',
   'spock.apply_change_logging accepts verbose');
my ($rc, undef, $err) = psql(2, "SET spock.apply_change_logging = 'everything'");
isnt($rc, 0, 'spock.apply_change_logging rejects an unknown value');
like($err, qr/invalid value for parameter "spock\.apply_change_logging"/, 'the rejection names the GUC');

# ---------------------------------------------------------------------------
note('none: no change records');
# ---------------------------------------------------------------------------
my $off = log_offset(2);
psql_or_bail(1, "INSERT INTO cl_same VALUES (1, 'one')");
ok(poll_query_until(2, 'SELECT count(*) = 1 FROM cl_same WHERE id = 1'), 'none: INSERT replicated');
unlike(log_since(2, $off), qr/spock apply change/, 'none: no JSON change record is written');

# ---------------------------------------------------------------------------
note('key_only: INSERT record with the key');
# ---------------------------------------------------------------------------
set_change_logging('key_only');
$off = log_offset(2);
psql_or_bail(1, "INSERT INTO cl_same VALUES (42, 'forty-two')");
ok(poll_query_until(2, 'SELECT count(*) = 1 FROM cl_same WHERE id = 42'), 'key_only: INSERT replicated');
my $line = wait_for_change_line(2, $off, qr/"action":"INSERT".*"table":"cl_same"/);
ok($line, 'key_only: the INSERT is logged as a spock apply change record');
SKIP: {
    skip 'no INSERT record to inspect', 5 unless $line;
    like($line, qr/"schema":"public"/, 'key_only: record carries the schema');
    like($line, qr/"table":"cl_same"/, 'key_only: record carries the table');
    like($line, qr/"pk":\{"id":"42"\}/, 'key_only: record carries the primary key');
    like($line, qr/"origin":/, 'key_only: record carries the origin');
    unlike($line, qr/"new":\{/, 'key_only: record omits the row payload');
}

# ---------------------------------------------------------------------------
note('verbose: UPDATE record with the row');
# ---------------------------------------------------------------------------
set_change_logging('verbose');
$off = log_offset(2);
psql_or_bail(1, "UPDATE cl_same SET name = 'forty-two v2' WHERE id = 42");
ok(poll_query_until(2, "SELECT name = 'forty-two v2' FROM cl_same WHERE id = 42"), 'verbose: UPDATE replicated');
$line = wait_for_change_line(2, $off, qr/"action":"UPDATE".*"table":"cl_same"/);
ok($line, 'verbose: the UPDATE is logged');
SKIP: {
    skip 'no UPDATE record to inspect', 2 unless $line;
    like($line, qr/"new":\{[^}]*"name":"forty-two v2"/, 'verbose: record includes the new row');
    like($line, qr/"pk":\{"id":"42"\}/, 'verbose: record still carries the primary key');
}

# ---------------------------------------------------------------------------
note('key_only: DDL applied through the queue is logged');
# ---------------------------------------------------------------------------
set_change_logging('key_only');
$off = log_offset(2);
psql_or_bail(1, q{
    SELECT spock.replicate_ddl($ddl$ ALTER TABLE public.cl_same ADD COLUMN created_at timestamptz $ddl$,
                               ARRAY['ddl_sql'])
});
ok(poll_query_until(2, "SELECT count(*) = 1 FROM information_schema.columns " .
                       "WHERE table_name = 'cl_same' AND column_name = 'created_at'"),
   'key_only: DDL replicated');
$line = wait_for_change_line(2, $off, qr/"action":"DDL"/);
ok($line, 'key_only: the DDL is logged as a change record');
SKIP: {
    skip 'no DDL record to inspect', 1 unless $line;
    like($line, qr/"sql":".*ALTER TABLE.*created_at/, 'key_only: DDL record carries the SQL text');
}

# ---------------------------------------------------------------------------
note('reordered columns: values are logged under their own names');
# ---------------------------------------------------------------------------
# attmap maps remote (id,a,b) to local (2,1,0): read at the remote index,
# id would be logged as 100, a as 10 and b as 1.
set_change_logging('verbose');
$off = log_offset(2);
psql_or_bail(1, 'INSERT INTO cl_reorder VALUES (1, 10, 100)');
ok(poll_query_until(2, 'SELECT count(*) = 1 FROM cl_reorder WHERE id = 1'), 'reorder: INSERT replicated');
is(scalar_query(2, "SELECT id || '/' || a || '/' || b FROM cl_reorder"), '1/10/100',
   'reorder: the row itself is applied correctly');
$line = wait_for_change_line(2, $off, qr/"action":"INSERT".*"table":"cl_reorder"/);
ok($line, 'reorder: INSERT record written');
SKIP: {
    skip 'no cl_reorder INSERT record', 3 unless $line;
    like($line, qr/"pk":\{"id":"1"\}/, 'reorder INSERT: pk.id is the id, not another column');
    like($line, qr/"new":\{[^}]*"a":"10"/, 'reorder INSERT: new.a is 10');
    like($line, qr/"new":\{[^}]*"b":"100"/, 'reorder INSERT: new.b is 100');
}

$off = log_offset(2);
psql_or_bail(1, 'UPDATE cl_reorder SET a = 11 WHERE id = 1');
ok(poll_query_until(2, 'SELECT a = 11 FROM cl_reorder WHERE id = 1'), 'reorder: UPDATE replicated');
$line = wait_for_change_line(2, $off, qr/"action":"UPDATE".*"table":"cl_reorder"/);
ok($line, 'reorder: UPDATE record written');
SKIP: {
    skip 'no cl_reorder UPDATE record', 3 unless $line;
    like($line, qr/"pk":\{"id":"1"\}/, 'reorder UPDATE: pk.id is 1');
    like($line, qr/"new":\{[^}]*"a":"11"/, 'reorder UPDATE: new.a is 11');
    like($line, qr/"new":\{[^}]*"b":"100"/, 'reorder UPDATE: new.b is 100');
}

# A DELETE carries only the replica identity, so every slot but id's is
# NULL; read at the remote index the pk would be null and the record could
# not say which row was deleted.
$off = log_offset(2);
psql_or_bail(1, 'DELETE FROM cl_reorder WHERE id = 1');
ok(poll_query_until(2, 'SELECT count(*) = 0 FROM cl_reorder WHERE id = 1'), 'reorder: DELETE replicated');
$line = wait_for_change_line(2, $off, qr/"action":"DELETE".*"table":"cl_reorder"/);
ok($line, 'reorder: DELETE record written');
SKIP: {
    skip 'no cl_reorder DELETE record', 2 unless $line;
    like($line, qr/"pk":\{"id":"1"\}/, 'reorder DELETE: pk.id identifies the deleted row');
    like($line, qr/"old":\{"id":"1"/, 'reorder DELETE: old.id is 1');
}

# key_only builds pk through the same index, so it is affected too.
set_change_logging('key_only');
$off = log_offset(2);
psql_or_bail(1, 'INSERT INTO cl_reorder VALUES (2, 20, 200)');
ok(poll_query_until(2, 'SELECT count(*) = 1 FROM cl_reorder WHERE id = 2'), 'reorder: key_only INSERT replicated');
$line = wait_for_change_line(2, $off, qr/"action":"INSERT".*"table":"cl_reorder"/);
ok($line, 'reorder: key_only INSERT record written');
SKIP: {
    skip 'no key_only cl_reorder INSERT record', 2 unless $line;
    like($line, qr/"pk":\{"id":"2"\}/, 'reorder key_only: pk.id is 2');
    unlike($line, qr/"new":\{/, 'reorder key_only: no row payload');
}

# ---------------------------------------------------------------------------
note('dropped column on the subscriber: no shift of later columns');
# ---------------------------------------------------------------------------
# Local layout is (id, dropped, a, b), attmap (0,2,3).  Slot 1 belongs to
# the dropped column and is never filled: read at the remote index, a is
# null and b prints the text pointer from slot 2 through int4out().
set_change_logging('verbose');
$off = log_offset(2);
psql_or_bail(1, "INSERT INTO cl_dropped VALUES (1, 'hello', 42)");
ok(poll_query_until(2, 'SELECT count(*) = 1 FROM cl_dropped WHERE id = 1'), 'dropped: INSERT replicated');
is(scalar_query(2, "SELECT id || '/' || a || '/' || b FROM cl_dropped"), '1/hello/42',
   'dropped: the row itself is applied correctly');
$line = wait_for_change_line(2, $off, qr/"action":"INSERT".*"table":"cl_dropped"/);
ok($line, 'dropped: INSERT record written');
SKIP: {
    skip 'no cl_dropped INSERT record', 3 unless $line;
    like($line, qr/"new":\{"id":"1","a":"hello","b":"42"\}/, 'dropped INSERT: every column logged with its own value');
    unlike($line, qr/"a":null/, 'dropped INSERT: no column reads the dropped slot');
    unlike($line, qr/"b":"-?\d{6,}"/, 'dropped INSERT: b is not a pointer printed as an integer');
}

$off = log_offset(2);
psql_or_bail(1, 'UPDATE cl_dropped SET b = 43 WHERE id = 1');
ok(poll_query_until(2, 'SELECT b = 43 FROM cl_dropped WHERE id = 1'), 'dropped: UPDATE replicated');
$line = wait_for_change_line(2, $off, qr/"action":"UPDATE".*"table":"cl_dropped"/);
ok($line, 'dropped: UPDATE record written');
SKIP: {
    skip 'no cl_dropped UPDATE record', 1 unless $line;
    like($line, qr/"new":\{"id":"1","a":"hello","b":"43"\}/, 'dropped UPDATE: every column logged with its own value');
}

# ---------------------------------------------------------------------------
note('text column in an int4 slot: the worker survives');
# ---------------------------------------------------------------------------
# Local layout is (id, b, a), attmap (0,2,1): slot 1 holds b's int4 42.
# Remote column 1 is text, so reading the slot by remote index hands 42 to
# textout(), which dereferences it and dies; the postmaster restarts every
# backend, the worker replays the same transaction and dies again, until
# the GUC goes off.  This is the last case in the file for that reason.
my $crash_off = log_offset(2);
psql_or_bail(1, "INSERT INTO cl_crash VALUES (1, 'hello', 42)");

# Race the two outcomes: on correct code the record appears, otherwise the
# worker dies first.  Whichever happens, stop waiting.
my $crashed    = 0;
my $crash_line = undef;
for (1 .. 600) {
    if (log_since(2, $crash_off) =~ /was terminated by signal \d+/) {
        $crashed = 1;
        last;
    }
    $crash_line = change_line(2, $crash_off, qr/"action":"INSERT".*"table":"cl_crash"/);
    last if $crash_line;
    usleep(100_000);
}
ok(!$crashed, 'swapped types: apply worker survives a text column read from an int4 slot');
SKIP: {
    skip 'apply worker crashed, no JSON record to inspect', 2 if $crashed;
    ok($crash_line, 'swapped types: INSERT record written');
    like($crash_line // '', qr/"new":\{"id":"1","a":"hello","b":"42"\}/,
         'swapped types INSERT: every column logged with its own value');
}

# Break any crash loop, then prove the node came back.  The instance may be
# restarting underneath us, which takes out any connection we hold, so
# retry until an attempt lands.
my $quiesced = 0;
for (1 .. 120) {
    if (psql(2, "ALTER SYSTEM SET spock.apply_change_logging = 'none'") == 0
        && psql(2, 'SELECT pg_reload_conf()') == 0)
    {
        $quiesced = 1;
        last;
    }
    sleep(1);    # the postmaster is restarting; nothing to poll but a connect attempt
}
ok($quiesced, 'change logging can be turned off on the subscriber');
ok(poll_query_until(2, 'SELECT count(*) = 1 FROM cl_crash WHERE id = 1', 't', 120),
   'swapped types: the change is applied once change logging is off');
is(scalar_query(2, "SELECT id || '/' || a || '/' || b FROM cl_crash"), '1/hello/42',
   'swapped types: the row itself is applied correctly');

psql_or_bail(1, "INSERT INTO cl_control VALUES (2, 'after')");
ok(poll_query_until(2, 'SELECT count(*) = 1 FROM cl_control WHERE id = 2', 't', 120),
   'subscriber is replicating after the divergent-layout cases');

psql(2, 'ALTER SYSTEM RESET spock.apply_change_logging');
psql(2, 'SELECT pg_reload_conf()');
destroy_cluster('teardown');
done_testing();
