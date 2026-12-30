#!/usr/bin/env perl
#
# 002_core_guc_read_retry_count.pl - the spock.read_retry_count parameter
#
# tier: pr
#
# spock.read_retry_count bounds the retry loop in spock_apply_heap_update()
# and spock_apply_heap_delete(): when the row a remote UPDATE or DELETE
# targets is not visible yet, the apply worker re-reads the local relation
# up to that many times.  The test asserts the parameter's default, its
# metadata (context, unit, range), that ALTER SYSTEM plus a reload changes
# it at run time, and that values outside the documented [0, 100] range
# are refused while the boundaries are accepted.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster psql_or_bail psql_fails
                 scalar_query set_guc reset_guc poll_query_until);

create_cluster(1, 'single node');

my $guc = 'spock.read_retry_count';

note('default and metadata');
is(scalar_query(1, "SHOW $guc"), '5', "$guc defaults to 5");
is(scalar_query(1, "SELECT context FROM pg_settings WHERE name = '$guc'"), 'sighup',
   "$guc can be changed with a reload");
is(scalar_query(1, "SELECT coalesce(unit, '') FROM pg_settings WHERE name = '$guc'"), '',
   "$guc is a plain count without a unit");
is(scalar_query(1, "SELECT min_val || '-' || max_val FROM pg_settings WHERE name = '$guc'"), '0-100',
   "$guc ranges from 0 to 100");

note('run-time change through ALTER SYSTEM and reload');
set_guc(1, $guc, 10);
ok(poll_query_until(1, "SHOW $guc", '10'), "$guc reads 10 in a new session after the reload");
reset_guc(1, $guc);
ok(poll_query_until(1, "SHOW $guc", '5'), "$guc returns to 5 after ALTER SYSTEM RESET");

note('range enforcement');
psql_fails(1, "ALTER SYSTEM SET $guc = -1", qr/-1 is outside the valid range/,
           "$guc refuses a value below 0");
psql_fails(1, "ALTER SYSTEM SET $guc = 101", qr/101 is outside the valid range/,
           "$guc refuses a value above 100");
psql_or_bail(1, "ALTER SYSTEM SET $guc = 0");
psql_or_bail(1, "SELECT pg_reload_conf()");
ok(poll_query_until(1, "SHOW $guc", '0'), "$guc accepts the lower boundary 0");
psql_or_bail(1, "ALTER SYSTEM SET $guc = 100");
psql_or_bail(1, "SELECT pg_reload_conf()");
ok(poll_query_until(1, "SHOW $guc", '100'), "$guc accepts the upper boundary 100");
reset_guc(1, $guc);

destroy_cluster('teardown');
done_testing();
