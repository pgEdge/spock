#!/usr/bin/env perl
#
# 205_sync_origin_without_pause.pl - initial sync from a provider without pause_apply_workers()
#
# tier: daily
#
# An initial sync pauses the provider's apply workers with
# spock.pause_apply_workers() while it creates its slot and reads the
# provider's progress, and resumes them with spock.resume_apply_workers().
# Both functions first shipped in 5.0.7, and a rolling upgrade pairs a new
# subscriber with a provider that predates them.  The sync worker must
# notice their absence up front, log one compatibility message instead of
# a raw "function does not exist" error, never call resume on such a
# provider, and complete the sync.  The test drops both functions on the
# provider to stand in for the old release, subscribes with a data copy
# and asserts the log, the copied row and ongoing replication.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster sub_create psql_or_bail
                 scalar_query sync_nodes log_offset log_since);

create_cluster(2, 'two-node cluster');

# Both functions are extension members, so they are detached from the
# extension before they can be dropped.
psql_or_bail(1, "ALTER EXTENSION spock DROP FUNCTION spock.pause_apply_workers()");
psql_or_bail(1, "ALTER EXTENSION spock DROP FUNCTION spock.resume_apply_workers()");
psql_or_bail(1, "DROP FUNCTION spock.pause_apply_workers()");
psql_or_bail(1, "DROP FUNCTION spock.resume_apply_workers()");
is(scalar_query(1, "SELECT count(*) FROM pg_proc WHERE proname IN " .
                   "('pause_apply_workers', 'resume_apply_workers')"), '0',
   'the provider has neither pause nor resume');

# A table to copy, so the sync worker takes the data copy path, whose
# resume call used to be unconditional, rather than a structure-only sync.
psql_or_bail(1, "CREATE TABLE t1 (a int PRIMARY KEY, b text)");
psql_or_bail(1, "INSERT INTO t1 VALUES (1, 'before_subscribe')");

# The sync worker on the subscriber issues the remote calls; its messages
# are in the subscriber's log.
my $log_off = log_offset(2);
sub_create(2, 'sub_n2_n1', 1, repsets => ['default'], sync_structure => 1,
           sync_data => 1, timeout => 60);
pass('the subscription replicates although the provider lacks pause and resume');
is(scalar_query(2, "SELECT b FROM t1 WHERE a = 1"), 'before_subscribe',
   'the initial copy brought the row');

my $log = log_since(2, $log_off);
like($log, qr/SPOCK: origin does not support spock\.pause_apply_workers\(\)/,
     'the subscriber logs one compatibility message');
unlike($log, qr/function spock\.(pause|resume)_apply_workers\(\) does not exist/,
       'neither function was called on the provider');

psql_or_bail(1, "INSERT INTO t1 VALUES (2, 'after_subscribe')");
ok(sync_nodes(1, 2), 'the subscriber applies after the sync');
is(scalar_query(2, "SELECT b FROM t1 WHERE a = 2"), 'after_subscribe',
   'replication continues after the sync without a pause');

destroy_cluster('teardown');
done_testing();
