#!/usr/bin/env perl
#
# 400_conflict_resolution_gucs.pl - the spock.conflict_resolution and
#                                           spock.conflict_log_level GUCs
#
# tier: pr
#
# spock.conflict_resolution names the resolver the apply worker uses for a
# resolvable conflict.  Only last_update_wins is offered: the error,
# apply_remote, keep_local and first_update_wins resolvers are compiled out
# of the enum until their behaviour is defined, so the GUC must reject them.
# spock.conflict_log_level sets the level of the "CONFLICT: ..." line each
# resolved conflict writes to the server log.  The test checks the defaults
# and the accepted values on a single node, then drives insert_exists
# conflicts from a provider into a subscriber and asserts that the line is
# emitted at the configured level, that a level below log_min_messages
# suppresses the line but not the spock.resolutions record, and that a level
# of error turns the conflict into an apply error handled by
# spock.exception_behaviour.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster sub_create set_guc reset_guc
                 psql psql_or_bail psql_fails scalar_query sync_nodes
                 wait_for_sub_status wait_for_exception_log
                 log_offset log_since wait_for_log);

create_cluster(2, 'two-node cluster');

note('defaults and accepted values');

is(scalar_query(1, "SHOW spock.conflict_resolution"), 'last_update_wins',
   'spock.conflict_resolution defaults to last_update_wins');
is(scalar_query(1, "SHOW spock.conflict_log_level"), 'log',
   'spock.conflict_log_level defaults to log');
is(scalar_query(1, "SELECT context FROM pg_settings WHERE name = 'spock.conflict_resolution'"),
   'superuser', 'spock.conflict_resolution is a superuser setting');
is(scalar_query(1, "SELECT enumvals::text FROM pg_settings WHERE name = 'spock.conflict_resolution'"),
   '{last_update_wins}', 'last_update_wins is the only resolver offered');

for my $resolver (qw(error apply_remote keep_local first_update_wins)) {
    psql_fails(1, "SET spock.conflict_resolution = '$resolver'",
               qr/invalid value for parameter "spock.conflict_resolution"/,
               "spock.conflict_resolution rejects $resolver");
}
psql_fails(1, "SET spock.conflict_log_level = 'loud'",
           qr/invalid value for parameter "spock.conflict_log_level"/,
           'spock.conflict_log_level rejects a value that is not a message level');
my ($rc) = psql(1, "SET spock.conflict_log_level = 'warning'; SET spock.conflict_log_level = 'debug2'");
is($rc, 0, 'spock.conflict_log_level accepts server message levels');

note('conflict line at the default level');

psql_or_bail(1, "CREATE TABLE conflict_level (id int PRIMARY KEY, val text)");
psql_or_bail(2, "CREATE TABLE conflict_level (id int PRIMARY KEY, val text)");
sub_create(2, 'sub_n2_n1', 1, repsets => ['default'],
           sync_structure => 0, sync_data => 0);

# An insert_exists conflict: the subscriber already holds the key when the
# provider's insert arrives.  The provider's row is newer, so it wins.
sub provoke_insert_exists {
    my ($id) = @_;
    psql_or_bail(2, "INSERT INTO conflict_level VALUES ($id, 'local')");
    psql_or_bail(1, "INSERT INTO conflict_level VALUES ($id, 'remote')");
}

my $conflict_line = qr/CONFLICT: remote insert_exists on relation public\.conflict_level \(local index conflict_level_pkey\)\. Resolution: apply_remote\./;

my $off = log_offset(2);
provoke_insert_exists(1);
ok(sync_nodes(1, 2), 'the conflicting insert has been applied on n2');
is(scalar_query(2, "SELECT val FROM conflict_level WHERE id = 1"), 'remote',
   'last_update_wins applies the newer remote row');
like(log_since(2, $off), qr/LOG:  $conflict_line/,
     'the resolved conflict is logged at LOG by default');

note('conflict line at a raised level');

set_guc(2, 'spock.conflict_log_level', 'warning');
$off = log_offset(2);
provoke_insert_exists(2);
ok(sync_nodes(1, 2), 'the second conflicting insert has been applied on n2');
like(log_since(2, $off), qr/WARNING:  $conflict_line/,
     'spock.conflict_log_level = warning emits the conflict line as a WARNING');

note('conflict line below log_min_messages');

# The cluster runs with log_min_messages = debug1, so debug2 is not emitted.
# The spock.resolutions record is gated separately and must still be written.
set_guc(2, 'spock.save_resolutions', 'on');
set_guc(2, 'spock.conflict_log_level', 'debug2');
$off = log_offset(2);
provoke_insert_exists(3);
ok(sync_nodes(1, 2), 'the third conflicting insert has been applied on n2');
is(scalar_query(2, "SELECT val FROM conflict_level WHERE id = 3"), 'remote',
   'the conflict is still resolved when its log line is suppressed');
unlike(log_since(2, $off), qr/CONFLICT: remote insert_exists/,
       'a conflict_log_level below log_min_messages suppresses the line');
is(scalar_query(2, "SELECT count(*) FROM spock.resolutions WHERE relname = 'public.conflict_level' AND remote_tuple::jsonb->>'id' = '3'"),
   '1', 'the suppressed conflict is still recorded in spock.resolutions');

note('conflict line at error');

# At error the report itself aborts the apply transaction, so the conflict
# becomes an exception.  With transdiscard the transaction is discarded and
# logged, and the subscription keeps replicating.
set_guc(2, 'spock.exception_behaviour', 'transdiscard');
set_guc(2, 'spock.conflict_log_level', 'error');
provoke_insert_exists(4);
ok(wait_for_exception_log(2, "table_name = 'conflict_level' AND operation = 'INSERT' AND error_message LIKE '%CONFLICT: remote insert_exists%'"),
   'a conflict reported at error level lands in spock.exception_log');
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating'),
   'the subscription keeps replicating after the discarded transaction');
ok(sync_nodes(1, 2), 'n2 is past the discarded transaction');
is(scalar_query(2, "SELECT val FROM conflict_level WHERE id = 4"), 'local',
   'the discarded transaction leaves the local row in place');

reset_guc(2, 'spock.conflict_log_level');
reset_guc(2, 'spock.exception_behaviour');
psql_or_bail(1, "INSERT INTO conflict_level VALUES (5, 'after')");
ok(sync_nodes(1, 2), 'replication continues after the level is reset');
is(scalar_query(2, "SELECT val FROM conflict_level WHERE id = 5"), 'after',
   'a later insert replicates normally');

destroy_cluster('teardown');
done_testing();
