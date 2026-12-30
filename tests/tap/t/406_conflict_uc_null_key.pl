#!/usr/bin/env perl
#
# 406_conflict_uc_null_key.pl - NULL keys in the secondary unique index scan
#                               of spock.check_all_uc_indexes
#
# tier: pr
#
# With spock.check_all_uc_indexes on, an applied INSERT whose primary key
# finds no local row is also probed against every other unique index of the
# table so that a secondary unique violation is resolved as a conflict
# instead of raised.  A NULL in a key column can never conflict (NULLs are
# distinct), so the probe must skip that index: an IS NULL search would
# otherwise return every NULL-keyed row of the table and discard them all,
# an O(rows) scan per applied insert.  n2 subscribes to n1.  The test checks
# the GUC, that NULL-keyed rows replicate next to each other without a
# false conflict, and then, from the index statistics on n2, that the
# non-NULL unique index is probed once per applied insert while the
# NULL-keyed one is never scanned.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster sub_create set_guc
                 psql_fails psql_or_bail scalar_query sync_nodes
                 poll_query_until log_offset log_since);

my $NROWS = $ENV{SPOCK_UC_TEST_ROWS} // 2000;   # applied inserts, one transaction
my $SEED  = $ENV{SPOCK_UC_SEED_ROWS} // 5000;   # NULL-keyed rows already on n2

create_cluster(2, 'two-node cluster');

note('spock.check_all_uc_indexes');

is(scalar_query(2, "SHOW spock.check_all_uc_indexes"), 'off',
   'spock.check_all_uc_indexes defaults to off');
psql_fails(2, "SET spock.check_all_uc_indexes = on",
           qr/cannot be changed now/,
           'spock.check_all_uc_indexes is a reload-time setting');
set_guc(2, 'spock.check_all_uc_indexes', 'on');
is(scalar_query(2, "SHOW spock.check_all_uc_indexes"), 'on',
   'spock.check_all_uc_indexes is on after ALTER SYSTEM and reload');

# nk is a nullable unique key column, always NULL here; nn a non-null one.
psql_or_bail(1, "CREATE TABLE nulltest (id bigint PRIMARY KEY, grp int NOT NULL, nn text NOT NULL, nk text)");
psql_or_bail(1, "CREATE UNIQUE INDEX nulltest_nn_uidx ON nulltest (grp, nn)");
psql_or_bail(1, "CREATE UNIQUE INDEX nulltest_nk_uidx ON nulltest (grp, nk)");
sub_create(2, 'sub_n2_n1', 1);
ok(poll_query_until(2, "SELECT count(*) FROM pg_indexes WHERE tablename = 'nulltest'", '3'),
   'the table and its two unique indexes replicated to n2');

note('NULL-keyed rows replicate without a false conflict');

my $off = log_offset(2);
psql_or_bail(1, "INSERT INTO nulltest VALUES (1, 1, 'a', NULL), (2, 1, 'b', NULL), (3, 1, 'c', 'k')");
ok(sync_nodes(1, 2), 'three rows replicated to n2');
is(scalar_query(2, "SELECT count(*) FROM nulltest WHERE nk IS NULL"), '2',
   'two rows with a NULL key coexist on n2');
unlike(log_since(2, $off), qr/CONFLICT:/, 'no conflict is reported for the NULL-keyed rows');

note('index scans of the applied inserts');

psql_or_bail(2, "INSERT INTO nulltest SELECT 100000 + g, 1, 'seed-' || g, NULL FROM generate_series(1, $SEED) g");
is(scalar_query(2, "SELECT count(*) FROM nulltest WHERE id > 100000"), "$SEED",
   "n2 holds $SEED local NULL-keyed rows");

sub idx_stat {
    my ($name, $col) = @_;
    return scalar_query(2,
        "SELECT coalesce($col, 0) FROM pg_stat_user_indexes WHERE indexrelname = '$name'") || 0;
}
my $base_nk_scan = idx_stat('nulltest_nk_uidx', 'idx_scan');
my $base_nn_scan = idx_stat('nulltest_nn_uidx', 'idx_scan');
my $base_nk_read = idx_stat('nulltest_nk_uidx', 'idx_tup_read');

# New primary keys, so the primary key lookup misses and the secondary
# probe runs; nn is non-null, nk is NULL.
psql_or_bail(1, "INSERT INTO nulltest SELECT 1000000 + g, 1, 'app-' || g, NULL FROM generate_series(1, $NROWS) g");
ok(sync_nodes(1, 2, undef, 300), "n2 applied the $NROWS inserts");
is(scalar_query(2, "SELECT count(*) FROM nulltest WHERE id > 1000000"), "$NROWS",
   'every applied row is on n2');

# The apply worker reports its statistics after each batch; wait for them.
my $threshold = int($NROWS * 0.9) + $base_nn_scan;
ok(poll_query_until(2,
       "SELECT coalesce(idx_scan, 0) >= $threshold FROM pg_stat_user_indexes WHERE indexrelname = 'nulltest_nn_uidx'"),
   'the index statistics of the apply worker are in');

my $nn_scan = idx_stat('nulltest_nn_uidx', 'idx_scan')     - $base_nn_scan;
my $nk_scan = idx_stat('nulltest_nk_uidx', 'idx_scan')     - $base_nk_scan;
my $nk_read = idx_stat('nulltest_nk_uidx', 'idx_tup_read') - $base_nk_read;

ok($nn_scan >= $NROWS * 0.9,
   "the non-null unique index is probed once per applied insert (idx_scan +$nn_scan of $NROWS)");
ok($nk_scan <= 5,
   "the NULL-keyed unique index is not scanned (idx_scan +$nk_scan)");
ok($nk_read <= $SEED,
   "no IS NULL scan reads the NULL-keyed rows (idx_tup_read +$nk_read, " . $NROWS * $SEED . " without the skip)");

destroy_cluster('teardown');
done_testing();
