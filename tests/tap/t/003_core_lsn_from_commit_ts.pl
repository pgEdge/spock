#!/usr/bin/env perl
#
# 003_core_lsn_from_commit_ts.pl - spock.get_lsn_from_commit_ts() on an idle node
#
# tier: pr
#
# spock.get_lsn_from_commit_ts(slot, ts) scans WAL from the slot's
# restart_lsn and returns the end LSN of the last local commit not newer
# than ts, or NULL when the question cannot be answered.  The scan reads WAL
# through the waiting page_read callback, which never reports end of WAL: it
# sleeps until somebody appends more.  Without a bound of its own the scan
# therefore hung on a node where nothing was happening, and the add-node
# workflow stalled behind it.
#
# A single node with no subscriptions is used deliberately: no apply
# workers, so once the setup settles nobody writes WAL and that case is
# reproduced exactly.  A regression makes the calls hang until
# statement_timeout fires rather than fail outright, so every call is
# bounded server-side and then checked two ways: it must have succeeded and
# it must have returned well under the server timeout.  The test also
# asserts that a commit made before the requested timestamp is found at or
# past its own LSN, that an unanswerable question yields NULL, that a NULL
# argument yields NULL, and that a physical slot is refused.

use strict;
use warnings;
use lib 't';
use Test::More;
use Time::HiRes qw(time);
use SpockTest qw(create_cluster destroy_cluster psql psql_or_bail psql_fails
                 scalar_query);

my $SERVER_TIMEOUT = 30;    # statement_timeout for each call
my $SLOW_THRESHOLD = 5;     # a call slower than this is treated as hung

create_cluster(1, 'single node without subscriptions');

# Any logical slot will do: the scan reads raw WAL and never decodes it.
psql_or_bail(1, "SELECT pg_create_logical_replication_slot('cts_probe', 'spock_output')");

# One local commit for the scan to find.  It has to write WAL of its own: a
# transaction that merely takes an xid does not flush its commit record on
# the way out, and the scan stops at the flush position.  The message prefix
# is not spock's, so nothing decodes it.
my $probe_lsn = scalar_query(1, "SELECT pg_logical_emit_message(true, 'cts_test', 'probe')");
like($probe_lsn, qr{^[0-9A-Fa-f]+/[0-9A-Fa-f]+$}, "probe commit written at $probe_lsn");

# scalar_query() strips whitespace, so ask for the ISO 8601 'T' form, which
# stays a valid timestamptz literal without its spaces.
my $after_commit = scalar_query(1,
    "SELECT to_char(now(), 'YYYY-MM-DD') || 'T' || to_char(now(), 'HH24:MI:SS.USOF')");
like($after_commit, qr{^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}}, 'captured a commit timestamp to search for');

# Let the node fall silent.  There is nothing to poll for here: the point is
# the absence of WAL activity, so that a scan without a bound of its own has
# nothing to wake it up.
sleep(5);

# Run a query under a server-side timeout and measure how long it took.  A
# hung call is cancelled by statement_timeout, which comes back as an error
# rather than as a slow success, so both the outcome and the time are
# checked.
sub timed_query {
    my ($sql, $what) = @_;
    my $started = time();
    my ($rc, $out, $err) = psql(1, "SET statement_timeout = '${SERVER_TIMEOUT}s';\n$sql");
    my $elapsed = time() - $started;

    is($rc, 0, "$what completed without error") or diag($err);
    cmp_ok($elapsed, '<', $SLOW_THRESHOLD,
           sprintf('%s returned in %.1fs (slow threshold %ds)', $what, $elapsed, $SLOW_THRESHOLD));
    return $out;
}

note('a recent commit is found');
# This is the call that used to hang: it reaches the end of WAL and, before
# the fix, waited there for WAL this idle node was never going to produce.
# The answer is the end of the commit record, so it is at or past the
# message LSN.
my $found = timed_query(
    "SELECT coalesce((spock.get_lsn_from_commit_ts('cts_probe', '$after_commit') >= '$probe_lsn'::pg_lsn)::text, 'NULL')",
    'scan for a recent commit');
is($found, 'true', 'the recent commit resolves to an LSN at or past the probe');

note('unanswerable questions');
# Nothing was committed before the year 2000, and the scan cannot look
# behind the slot's restart_lsn anyway.  NULL rather than an error: a caller
# about to advance a slot must check for it, since
# pg_replication_slot_advance() is STRICT and would take NULL as success.
my $unknown = timed_query(
    "SELECT coalesce(spock.get_lsn_from_commit_ts('cts_probe', '2000-01-01T00:00:00+00')::text, 'NULL')",
    'scan for an ancient commit');
is($unknown, 'NULL', 'a timestamp before the slot existed yields NULL');

is(scalar_query(1, "SELECT coalesce(spock.get_lsn_from_commit_ts('cts_probe', NULL)::text, 'NULL')"),
   'NULL', 'a NULL commit timestamp yields NULL');

note('a physical slot is refused');
psql_or_bail(1, "SELECT pg_create_physical_replication_slot('cts_phys', true)");
psql_fails(1, "SELECT spock.get_lsn_from_commit_ts('cts_phys', now())",
           qr/not a logical replication slot/, 'a physical slot is rejected rather than scanned');
psql_or_bail(1, "SELECT pg_drop_replication_slot('cts_phys')");
psql_or_bail(1, "SELECT pg_drop_replication_slot('cts_probe')");

destroy_cluster('teardown');
done_testing();
