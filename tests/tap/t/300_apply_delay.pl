#!/usr/bin/env perl
#
# 300_apply_delay.pl - the apply_delay subscription option holds back apply
#
# tier: pr
#
# A subscription created with apply_delay (or given one later through
# spock.sub_alter_options) applies every remote transaction no earlier than
# its remote commit timestamp plus the delay: handle_begin() sleeps for the
# remainder of the delay before the first change of each transaction.  The
# test drives a provider/subscriber pair, measures when rows become visible
# on the subscriber relative to their commit on the provider, and asserts
# the option is stored, honoured per transaction, and that a changed delay
# takes effect through the worker restart that sub_alter_options triggers
# (the stream options are read at worker start).

use strict;
use warnings;
use lib 't';
use Test::More;
use Time::HiRes qw(time sleep);
use SpockTest qw(
    create_cluster destroy_cluster
    psql_or_bail scalar_query sub_create sync_nodes
    wait_for_sub_status wait_for_row poll_query_until apply_worker_pid
);

# Seconds from the moment $insert_sql commits on n1 until the row matching
# $where is visible on n2.  undef when it does not arrive within $timeout.
sub seconds_until_applied {
    my ($insert_sql, $where, $timeout) = @_;
    $timeout //= 30;
    my $t0 = time();
    psql_or_bail(1, $insert_sql);
    return wait_for_row(2, 'delayed', $where, $timeout) ? time() - $t0 : undef;
}

create_cluster(2, 'provider and subscriber cluster');

psql_or_bail($_, "CREATE TABLE delayed (id int PRIMARY KEY, val text)") for 1, 2;

note('subscription option');

sub_create(2, 'sub_delay', 1, repsets => ['default'], sync_structure => 0,
           sync_data => 0, extra => "apply_delay := '3 seconds'::interval");

is(scalar_query(2, "SELECT sub_apply_delay FROM spock.subscription WHERE sub_name = 'sub_delay'"),
   '00:00:03', 'spock.subscription stores apply_delay as given');
is(scalar_query(2, "SELECT status FROM spock.sub_show_status('sub_delay')"),
   'replicating', 'a delayed subscription is replicating');

note('a single transaction is applied after the delay');

my $elapsed = seconds_until_applied("INSERT INTO delayed VALUES (1, 'first')", 'id = 1');
ok(defined $elapsed, 'the delayed row arrives on the subscriber');
cmp_ok($elapsed, '>=', 3, sprintf('the row was applied no earlier than 3 s after commit (%.1f s)', $elapsed // -1));
cmp_ok($elapsed, '<', 20, 'the row was not held back much longer than the delay');

note('every transaction is delayed on its own commit time');

my $t_second = time();
psql_or_bail(1, "INSERT INTO delayed VALUES (2, 'second')");
is(scalar_query(2, "SELECT count(*) FROM delayed WHERE id = 2"), '0',
   'a just-committed transaction is not visible on the subscriber yet');
# A third transaction 1.5 s behind the second: each waits for its own
# commit time plus the delay, so when the second lands the third is still
# held back.  Nothing can be polled for here; the gap between the two commit
# timestamps is the thing being set up, and it must be wider than the poll
# interval that detects the second row.
sleep(1.5);
my $t_third = time();
psql_or_bail(1, "INSERT INTO delayed VALUES (3, 'third')");
ok(wait_for_row(2, 'delayed', 'id = 2', 30), 'the second transaction arrives');
cmp_ok(time() - $t_second, '>=', 3, 'the second transaction waited its own delay');
is(scalar_query(2, "SELECT count(*) FROM delayed WHERE id = 3"), '0',
   'the third transaction is still held back while the second has landed');
ok(wait_for_row(2, 'delayed', 'id = 3', 30), 'the third transaction arrives');
cmp_ok(time() - $t_third, '>=', 3, 'the third transaction waited its own delay');
is(scalar_query(2, "SELECT string_agg(id::text, ',' ORDER BY id) FROM delayed"), '1,2,3',
   'delayed transactions are applied in commit order');

note('sub_alter_options changes the delay through a worker restart');

# The apply worker reads apply_delay when it starts, so altering the option
# signals the running worker to exit and the manager starts a new one.
my $pid_before = apply_worker_pid(2, 'sub_delay');
like($pid_before, qr/^\d+$/, 'found the apply worker before the alter');

psql_or_bail(2, q{SELECT spock.sub_alter_options('sub_delay', '{"apply_delay": "0"}')});
is(scalar_query(2, "SELECT sub_apply_delay FROM spock.subscription WHERE sub_name = 'sub_delay'"),
   '00:00:00', 'sub_alter_options stores the new apply_delay');
ok(poll_query_until(2, "SELECT count(*) = 0 FROM pg_stat_activity WHERE pid = $pid_before", 't', 30),
   'the running worker exits after the alter');
my $pid_after = apply_worker_pid(2, 'sub_delay', 60);
like($pid_after, qr/^\d+$/, 'a new apply worker is started');
isnt($pid_after, $pid_before, 'the new worker is a different process');
ok(wait_for_sub_status(2, 'sub_delay', 'replicating', 60), 'the new worker is replicating');

$elapsed = seconds_until_applied("INSERT INTO delayed VALUES (4, 'no delay')", 'id = 4');
ok(defined $elapsed, 'a row sent to the new worker arrives');
cmp_ok($elapsed, '<', 3, sprintf('the new worker applies without delay (%.1f s)', $elapsed // -1));

psql_or_bail(2, q{SELECT spock.sub_alter_options('sub_delay', '{"apply_delay": "1 second"}')});
ok(poll_query_until(2, "SELECT count(*) = 0 FROM pg_stat_activity WHERE pid = $pid_after", 't', 30),
   'the worker exits again after the second alter');
ok(wait_for_sub_status(2, 'sub_delay', 'replicating', 60),
   'the worker started with a one second delay is replicating');
$elapsed = seconds_until_applied("INSERT INTO delayed VALUES (5, 'one second')", 'id = 5');
ok(defined $elapsed, 'a row under the one second delay arrives');
cmp_ok($elapsed, '>=', 1, 'the new delay is honoured by the new worker');

ok(sync_nodes(1, 2), 'subscriber is in sync with the provider at the end');
is(scalar_query(2, "SELECT count(*) FROM delayed"), '5', 'every delayed row was applied');

destroy_cluster('teardown');
done_testing();
