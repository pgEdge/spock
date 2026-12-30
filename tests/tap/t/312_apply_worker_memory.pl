#!/usr/bin/env perl
#
# 312_apply_worker_memory.pl - apply worker memory stays bounded while replaying a large transaction
#
# tier: daily
#
# When the apply worker resumes a transaction that an earlier worker left
# in flight, it runs with use_try_block set: every row is applied in a
# subtransaction and log_insert_exception() runs after each.  That
# function used to run with CurrentMemoryContext left at
# TopTransactionContext by RollbackAndReleaseCurrentSubTransaction(), so
# every palloc in it (jsonb_in, CStringGetTextDatum, heap_form_tuple)
# accumulated until the outer transaction committed, about 4 KB a row.
# The test reproduces the field sequence: a large single-transaction
# INSERT on the provider, the subscription disabled immediately while the
# worker is mid-transaction (the in-flight commit_lsn stays in shared
# memory), then re-enabled so the new worker resumes the same BEGIN under
# use_try_block.  It samples the worker's RSS while it applies and asserts
# the growth stays far below the leak.  Whether the worker is caught
# mid-transaction depends on the machine; when it is not, the RSS
# assertions skip with the reason.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(
    create_cluster destroy_cluster
    psql_or_bail scalar_query sub_create
    wait_for_sub_status wait_for_row poll_query_until
    log_offset log_since
);

my $NROWS   = $ENV{SPOCK_LEAK_ROWS}    // 200000;
my $TIMEOUT = $ENV{SPOCK_LEAK_TIMEOUT} // 180;

# The leak was ~4 KB a row, ~800 MB at 200k rows.  The legitimate peak of
# a healthy worker on a CI runner was ~270 MB (heap and index buffers,
# catalog cache, MessageContext growth that is only reset on commit), so
# 500 MB sits between the two.
my $RSS_GROWTH_KB = $ENV{SPOCK_LEAK_RSS_GROWTH_KB} // 500_000;

create_cluster(2, 'provider and subscriber cluster');

# Two extra unique indexes so that per-row apply does enough work to keep
# the worker busy through the disable window.
for my $n (1, 2) {
    psql_or_bail($n, q{
        SET spock.enable_ddl_replication = off;
        CREATE TABLE mem_t (id int PRIMARY KEY, k1 text NOT NULL, k2 text NOT NULL, body text);
        CREATE UNIQUE INDEX mem_t_k1_uidx ON mem_t (k1);
        CREATE UNIQUE INDEX mem_t_k2_uidx ON mem_t (k2);
    });
}
psql_or_bail(1, "SELECT spock.repset_add_table('default', 'mem_t')");
sub_create(2, 's_mem', 1, repsets => ['default', 'default_insert_only'],
           sync_structure => 0, sync_data => 0);

note('replication is up');

psql_or_bail(1, "INSERT INTO mem_t VALUES (0, 'warmup_k1', 'warmup_k2', 'warmup')");
ok(wait_for_row(2, 'mem_t', 'id = 0'), 'warm-up row applied');

note('a large transaction is interrupted mid-apply and resumed');

psql_or_bail(1, "INSERT INTO mem_t SELECT g, 'k1_'||g, 'k2_'||g, repeat('x', 256) FROM generate_series(1, $NROWS) g");

# Wait until the worker is inside the transaction, then disable the
# subscription immediately: the worker exits without reaching
# handle_commit and the in-flight commit_lsn stays in shared memory.
my $in_xact = "SELECT count(*) >= 1 FROM pg_stat_activity " .
              "WHERE application_name LIKE 'spock apply%' AND xact_start IS NOT NULL";
ok(poll_query_until(2, $in_xact, 't', 60), 'apply worker is inside the large transaction');
psql_or_bail(2, "SELECT spock.sub_disable('s_mem', true)");
ok(wait_for_sub_status(2, 's_mem', 'disabled', 30), 'subscription disabled mid-apply');
is(scalar_query(2, "SELECT count(*) FROM mem_t"), '1', 'nothing of the large transaction is committed yet');

# The new worker resumes the same BEGIN and engages use_try_block because
# its exception log slot's commit_lsn matches.
psql_or_bail(2, "SELECT spock.sub_enable('s_mem', true)");
my $apply_pid;
if (poll_query_until(2, $in_xact, 't', $TIMEOUT)) {
    $apply_pid = scalar_query(2,
        "SELECT pid FROM pg_stat_activity WHERE application_name LIKE 'spock apply%' " .
        "AND xact_start IS NOT NULL ORDER BY backend_start DESC LIMIT 1");
}
my $busy = defined $apply_pid && $apply_pid =~ /^\d+$/;

note('worker memory while the resumed transaction is applied');

# RSS is read from ps: it is observable from outside the worker and does
# not race with the worker's CHECK_FOR_INTERRUPTS the way
# pg_log_backend_memory_contexts() does.
sub rss_kb {
    my ($pid) = @_;
    my $out = `ps -o rss= -p $pid 2>/dev/null`;
    $out =~ s/^\s+|\s+$//g;
    return ($out =~ /^\d+$/) ? int($out) : undef;
}

my $baseline_rss = $busy ? rss_kb($apply_pid) : undef;
my $peak_rss     = $baseline_rss // 0;
my $samples      = 0;
my $applied      = 0;
if ($busy && defined $baseline_rss) {
    # One sample a second while the worker applies; polling for the row
    # count and sampling RSS are the same loop.
    for (1 .. $TIMEOUT) {
        my $cur = rss_kb($apply_pid);
        if (defined $cur) {
            $peak_rss = $cur if $cur > $peak_rss;
            $samples++;
        }
        $applied = scalar_query(2, "SELECT count(*) FROM mem_t") || 0;
        last if $applied > $NROWS;
        sleep(1);
    }
}
my $rss_delta = ($busy && defined $baseline_rss) ? $peak_rss - $baseline_rss : 0;
$rss_delta = 0 if $rss_delta < 0;

SKIP: {
    skip 'apply worker not caught mid-transaction (fast machine); the leak window is too short to measure here', 3
        unless $busy && defined $baseline_rss;
    ok($busy, "the resumed apply worker is mid-transaction (pid $apply_pid)");
    ok($samples > 0, "sampled the worker's RSS ($samples samples, baseline ${baseline_rss} KB)");
    ok($rss_delta < $RSS_GROWTH_KB,
       sprintf('apply worker RSS growth stays under %.0f MB (grew %.1f MB)',
               $RSS_GROWTH_KB / 1024, $rss_delta / 1024));
}

note('the transaction completes');

ok(poll_query_until(2, "SELECT count(*) = " . ($NROWS + 1) . " FROM mem_t", 't', $TIMEOUT),
   'every row of the large transaction is applied');
ok(wait_for_sub_status(2, 's_mem', 'replicating', 30), 'subscription is replicating');

destroy_cluster('teardown');
done_testing();
