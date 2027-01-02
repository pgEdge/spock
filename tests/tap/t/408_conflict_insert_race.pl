#!/usr/bin/env perl
#
# 408_conflict_insert_race.pl - an applied INSERT racing a local writer for
#                               the same unique key
#
# tier: daily
#
# An applied INSERT must resolve against a conflicting local row even when
# that row appears after the apply worker has already looked for it and
# found nothing.  The lookup runs a scan a concurrent local writer can race,
# and it runs before the tuple is stored, so a row committed in between is
# missed either way.  The apply path therefore stores the tuple
# speculatively and lets the unique index arbitrate: the index sees the key
# under a page lock and reports a duplicate instead of raising one, so the
# lookup on the next pass finds that row and hands it to conflict
# resolution.
#
# First the conflicting row is already committed when the index reports it.
# Then the competitor is still in progress at that moment, on a unique index
# the lookup does not search; the worker must wait for that transaction
# before it tries again.  Every ending is covered: the holder aborts and the
# applied row takes the key; it commits with spock.check_all_uc_indexes off
# and the worker raises the duplicate key at once, naming the holder's row;
# it commits with the GUC on and the next lookup finds its row; and a
# temporal unique constraint (PG18, btree_gist) arbitrates the same way.
# Last, spock.non_conflicting_inserts skips the lookup and the speculative
# store altogether.
#
# The race is produced deterministically: the worker is held at the
# 'spock-insert-conflict-stall' injection point, exactly between the lookup
# and the store, while the conflicting row is committed locally.  Needs
# PostgreSQL's injection_points module (--enable-injection-points); the
# test skips otherwise.

use strict;
use warnings;
use lib 't';
use Test::More;
use IPC::Run;
use SpockTest qw(create_cluster destroy_cluster sub_create set_guc reset_guc
                 psql_or_bail scalar_query poll_query_until wait_for_row
                 wait_for_sub_status wait_for_exception_log
                 pg_bin node_port log_offset log_since wait_for_log);

my $pkglibdir = `"@{[pg_bin()]}/pg_config" --pkglibdir`;
chomp $pkglibdir;
plan skip_all => "server not built with --enable-injection-points " .
                 "(no injection_points module in $pkglibdir)"
    unless -e "$pkglibdir/injection_points.so" || -e "$pkglibdir/injection_points.dylib";

create_cluster(2, 'two-node cluster');

# The injection point fires in the subscriber's apply worker, so n2 preloads
# the module.  That is a postmaster-start GUC, so restart before any
# subscription exists.
set_guc(2, 'shared_preload_libraries', 'spock, injection_points', restart => 1);
psql_or_bail(2, "CREATE EXTENSION injection_points");

for my $n (1, 2) {
    psql_or_bail($n, "CREATE TABLE conf_tab(a int PRIMARY KEY, data text)");
    # A second unique index outside the replica identity.  With
    # spock.check_all_uc_indexes off (the default) the lookup never searches
    # it, but it is an arbiter all the same.
    psql_or_bail($n, "CREATE TABLE uc_tab(a int PRIMARY KEY, b int UNIQUE, data text)");
}

# From PG18 a unique constraint WITHOUT OVERLAPS is a GiST index that is a
# unique index and an exclusion constraint at once, so it arbitrates too,
# and waiting for its holder must not take it for a btree.
my $temporal = scalar_query(2,
    "SELECT current_setting('server_version_num')::int >= 180000 " .
    "AND EXISTS (SELECT 1 FROM pg_available_extensions WHERE name = 'btree_gist')") eq 't';
if ($temporal) {
    for my $n (1, 2) {
        psql_or_bail($n, "CREATE EXTENSION btree_gist");
        psql_or_bail($n,
            "CREATE TABLE tp_tab(a int PRIMARY KEY, id int, valid_at int4range, " .
            "data text, UNIQUE (id, valid_at WITHOUT OVERLAPS))");
    }
}

sub_create(2, 'sub_n2_n1', 1, sync_structure => 0, sync_data => 0);

my $point = 'spock-insert-conflict-stall';

# The injection point reports a wait event named after itself, so the worker
# sitting in it is visible in pg_stat_activity.
sub apply_workers_waiting_on {
    my ($cond) = @_;
    return scalar_query(2,
        "SELECT count(*) FROM pg_stat_activity " .
        "WHERE application_name LIKE 'spock apply %' AND $cond");
}
sub wait_for_apply_in_injection_point {
    return poll_query_until(2,
        "SELECT count(*) >= 1 FROM pg_stat_activity " .
        "WHERE application_name LIKE 'spock apply %' AND wait_event = '$point'", 't', 60);
}
sub wait_for_apply_on_xact_lock {
    return poll_query_until(2,
        "SELECT count(*) >= 1 FROM pg_stat_activity " .
        "WHERE application_name LIKE 'spock apply %' " .
        "AND wait_event_type = 'Lock' AND wait_event = 'transactionid'", 't', 60);
}

note('conflicting row committed while the worker is held');

psql_or_bail(2, "SELECT injection_points_attach('$point', 'wait')");
my $off = log_offset(2);

# The insert replicates, the apply worker looks for a conflicting local row,
# finds none, and stops between that answer and storing the tuple.
psql_or_bail(1, "INSERT INTO conf_tab(a, data) VALUES (1, 'frompub')");
ok(wait_for_apply_in_injection_point(),
   'the apply worker is held between the conflict lookup and the insert');

# Make the lookup's answer stale: commit the conflicting row locally.
psql_or_bail(2, "INSERT INTO conf_tab(a, data) VALUES (1, 'fromsub')");
psql_or_bail(2, "SELECT injection_points_detach('$point')");
psql_or_bail(2, "SELECT injection_points_wakeup('$point')");

ok(wait_for_log(2, qr/CONFLICT: remote insert_exists/, $off, 60),
   'the insert is reported as an insert_exists conflict');
unlike(log_since(2, $off), qr/duplicate key value violates unique constraint/,
       'no duplicate key violation: the index conflict is resolved, not raised');
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating'), 'the subscription is still replicating');
# Which row wins is conflict resolution's decision; exactly one survives.
is(scalar_query(2, "SELECT count(*) FROM conf_tab WHERE a = 1"), '1',
   'exactly one row for a = 1 survives');
psql_or_bail(1, "INSERT INTO conf_tab(a, data) VALUES (2, 'after')");
ok(wait_for_row(2, 'conf_tab', 'a = 2', 60), 'a later insert still replicates');

note('conflicting row still in progress when the index reports it');

# A local session that holds its transaction open between statements.
sub start_holder {
    my %h = (in => '', out => '');
    $h{run} = IPC::Run::start(
        [ pg_bin() . '/psql', '-X', '-q', '-A', '-t', '-v', 'ON_ERROR_STOP=1',
          '-p', node_port(2), '-d', 'regression', '-U', 'regression' ],
        '<', \$h{in}, '>', \$h{out}, '2>&1', IPC::Run::timeout(180));
    return \%h;
}
sub holder_run {
    my ($h, $sql, $marker) = @_;
    $h->{in} .= "$sql\nSELECT '$marker';\n";
    until ($h->{out} =~ /\Q$marker\E/) {
        die "holder session ended early: $h->{out}" unless $h->{run}->pumpable;
        $h->{run}->pump;
    }
}
sub holder_finish {
    my ($h, $sql) = @_;
    holder_run($h, $sql, 'holder-done');
    $h->{in} .= "\\q\n";
    $h->{run}->finish;
}

# Disarm the point.  Detaching does not release a worker already parked in
# it, so wake that one too: should the worker fail to wait for the holder,
# it is parked there again, and leaving it so would turn the failure into a
# hang.
sub release_point {
    psql_or_bail(2, "SELECT injection_points_detach('$point')");
    psql_or_bail(2, "SELECT injection_points_wakeup('$point')")
        if apply_workers_waiting_on("wait_event = '$point'") ne '0';
}

# One holder scenario: the remote row $remote meets a local holder that
# inserted $local and is still in progress when the index reports it; the
# holder then ends with $finish.  The worker, having lost the race, must
# wait for the holder before its next pass.  The point stays armed across
# the wakeup to tell the two apart: a worker that waits blocks on the
# holder's transaction lock; one that does not goes straight round the loop
# and parks at the point again.
sub race_with_holder {
    my ($table, $remote, $local, $label, $finish) = @_;

    psql_or_bail(2, "SELECT injection_points_attach('$point', 'wait')");
    psql_or_bail(1, "INSERT INTO $table VALUES $remote");
    ok(wait_for_apply_in_injection_point(),
       "($label) the apply worker is held before storing the row");

    my $holder = start_holder();
    holder_run($holder, "BEGIN; INSERT INTO $table VALUES $local;", 'holder-has-key');

    psql_or_bail(2, "SELECT injection_points_wakeup('$point')");
    ok(wait_for_apply_on_xact_lock(),
       "($label) after losing the race the worker waits for the holder");
    is(apply_workers_waiting_on("wait_event = '$point'"), '0',
       "($label) the worker did not go round the loop without waiting");

    release_point();
    holder_finish($holder, "$finish;");
}

# Holder aborts: the next pass looks on the primary key only, finds
# nothing, and the key is free for the store.
$off = log_offset(2);
race_with_holder('uc_tab', "(1, 7, 'frompub')", "(100, 7, 'fromsub')", 'holder aborts', 'ROLLBACK');
ok(poll_query_until(2, "SELECT data FROM uc_tab WHERE b = 7", 'frompub', 60),
   'once the holder aborts, the applied row takes the key');
unlike(log_since(2, $off), qr/duplicate key value violates unique constraint/,
       'no duplicate key violation while waiting for a holder that aborts');
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating'),
   'the subscription is still replicating after the holder aborts');

# Holder commits with spock.check_all_uc_indexes off: no later pass can
# find its row, since the lookup does not search b, so the worker raises
# the duplicate key as soon as the holder commits.  The holder's row goes
# to the exception log as the local tuple.  The cluster runs with
# exception_behaviour = sub_disable; discard keeps replication going and
# replays the failed insert on its own, so its log entry carries the tuple.
set_guc(2, 'spock.exception_behaviour', 'discard');
psql_or_bail(1, "INSERT INTO conf_tab(a, data) VALUES (5, 'reloaded')");
ok(wait_for_row(2, 'conf_tab', 'a = 5', 60), 'the worker is past the exception_behaviour reload');

race_with_holder('uc_tab', "(3, 9, 'frompub')", "(300, 9, 'fromsub')", 'holder commits, b not searched', 'COMMIT');
ok(wait_for_exception_log(2,
       "table_name = 'uc_tab' AND operation = 'INSERT' " .
       "AND error_message LIKE '%duplicate key%uc_tab_b_key%' " .
       "AND local_tup::text LIKE '%fromsub%'", 60),
   'the duplicate key on b is logged with the holder as the local tuple');
is(scalar_query(2, "SELECT count(*) > 0 FROM spock.events WHERE detail LIKE '%Key (b)=(9) already exists in local row (%'"),
   't', 'the reported error names the local row that holds the key');
is(scalar_query(2, "SELECT data FROM uc_tab WHERE b = 9"), 'fromsub', 'the holder keeps its key');
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating'),
   'the subscription is still replicating after the unresolvable conflict');
reset_guc(2, 'spock.exception_behaviour');

# Holder commits with spock.check_all_uc_indexes on: the next pass searches
# b too, finds the holder's row, and resolves the insert as a conflict.
set_guc(2, 'spock.check_all_uc_indexes', 'on');
psql_or_bail(1, "INSERT INTO conf_tab(a, data) VALUES (4, 'reloaded')");
ok(wait_for_row(2, 'conf_tab', 'a = 4', 60), 'the worker is past the check_all_uc_indexes reload');

$off = log_offset(2);
race_with_holder('uc_tab', "(2, 8, 'frompub')", "(200, 8, 'fromsub')", 'holder commits', 'COMMIT');
ok(wait_for_log(2, qr/CONFLICT: remote insert_exists/, $off, 60),
   'a holder that commits is found and resolved as insert_exists');
unlike(log_since(2, $off), qr/duplicate key value violates unique constraint/,
       'no duplicate key violation while waiting for a holder that commits');
is(scalar_query(2, "SELECT count(*) FROM uc_tab WHERE b = 8"), '1', 'exactly one row for b = 8 survives');
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating'),
   'the subscription is still replicating after the holder commits');
reset_guc(2, 'spock.check_all_uc_indexes');

note('temporal unique constraint');

SKIP: {
    skip 'needs PG18 or later and btree_gist', 6 unless $temporal;

    $off = log_offset(2);
    race_with_holder('tp_tab', "(1, 5, '[1,10)', 'frompub')", "(100, 5, '[5,15)', 'fromsub')",
                     'temporal holder aborts', 'ROLLBACK');
    ok(poll_query_until(2, "SELECT data FROM tp_tab WHERE id = 5", 'frompub', 60),
       'once the temporal holder aborts, the applied row takes the period');
    unlike(log_since(2, $off), qr/TRAP:|terminated by signal|conflicting key value violates exclusion constraint/,
           'no crash and no exclusion violation while waiting for the temporal holder');
    ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating'),
       'the subscription is still replicating after the temporal holder aborts');
}

note('spock.non_conflicting_inserts');

# The operator asserts that the race cannot happen on their cluster: the
# apply worker then takes neither the lookup nor the speculative store, so
# an insert replicates straight through while the stall point is armed.
set_guc(2, 'spock.non_conflicting_inserts', 'on', restart => 1);
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating'),
   'the subscription is replicating again after the restart');
# The restart cleared the module's shared state, so arm the point again.
psql_or_bail(2, "SELECT injection_points_attach('$point', 'wait')");
psql_or_bail(1, "INSERT INTO conf_tab(a, data) VALUES (3, 'direct')");
ok(wait_for_row(2, 'conf_tab', 'a = 3', 60), 'the insert replicates without the speculative path');
is(apply_workers_waiting_on("wait_event = '$point'"), '0', 'the apply worker never reached the stall point');
psql_or_bail(2, "SELECT injection_points_detach('$point')");

destroy_cluster('teardown');
done_testing();
