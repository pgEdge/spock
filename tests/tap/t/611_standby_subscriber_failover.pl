#!/usr/bin/env perl
#
# 611_standby_subscriber_failover.pl - a promoted standby of a subscriber resumes cleanly
#
# tier: pr
#
# The apply worker records how far it has applied in the subscription's
# replication origin, but the commit records it writes name the
# transaction's origin node instead, which is what conflict resolution and
# forwarding need.  Crash recovery and a physical standby replay only what
# the WAL says, so the subscription's origin was once left where the last
# checkpoint or base backup put it.  A standby promoted after a clean
# switchover then asked the provider to resend from there, and the
# provider resent everything after its slot's confirmed position: tables
# with a primary key absorbed that as conflicts, tables without one got
# the rows twice.
#
# n2 subscribes to n1.  A standby of n2 streams until it holds everything
# n2 has and its subscription origin matches n2's.  n2 is then stopped and
# the standby promoted, as a cluster manager would do it.  The promoted
# node resumes the subscription, and once it has caught up with new rows
# on n1 it holds every row exactly once.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster create_standby promote_standby
                 stop_standby start_standby stop_node psql_or_bail scalar_query
                 sub_create poll_query_until wait_for_table_count
                 wait_for_standby_catchup);

create_cluster(2, 'two nodes');

# A table without a primary key, which is what makes a replay visible, and
# one with a primary key, which hides it.
psql_or_bail(1, "CREATE TABLE history (id int, batch int, note text);
                 CREATE TABLE keyed (id int PRIMARY KEY, batch int)");
sub_create(2, 'sub_n2_n1', 1, repsets => ['default', 'default_insert_only']);

psql_or_bail(1, "INSERT INTO history SELECT g, 0, 'base' FROM generate_series(1, 100) g;
                 INSERT INTO keyed SELECT g, 0 FROM generate_series(1, 100) g");
ok(wait_for_table_count(2, 'history', 100, 30), 'the base rows reached n2');

# ---------------------------------------------------------------------------
note('a standby of the subscriber');
# ---------------------------------------------------------------------------
create_standby(2, name => 'sb1');
is(scalar_query('sb1', "SELECT pg_is_in_recovery()"), 't', 'the standby is in recovery');

# Traffic in several transactions, so the origin has moved well past the
# base backup by the time the standby is promoted.
for my $batch (1 .. 20) {
    psql_or_bail(1, "INSERT INTO history SELECT g, $batch, 'batch' FROM generate_series(1, 10) g;
                     INSERT INTO keyed SELECT $batch * 1000 + g, $batch FROM generate_series(1, 10) g");
}
my $n1_rows = scalar_query(1, "SELECT count(*) FROM history");
is($n1_rows, '300', 'n1 holds 300 history rows');
ok(wait_for_table_count(2, 'history', $n1_rows, 60), 'n2 holds everything n1 has');
ok(wait_for_standby_catchup('sb1', 60), 'the standby replayed everything n2 applied');
is(scalar_query('sb1', "SELECT count(*) FROM history"), $n1_rows, 'so the standby holds it too');

# The decisive check.  The subscription's origin on n2 says how far it has
# applied; the standby, which holds the same rows, must say the same, or
# it will ask the provider to start from wherever its base backup left
# off.  Whether that turns into duplicate rows depends on how far the
# provider's slot had advanced at that moment, which is why the row counts
# alone are not a reliable test.
my $origin_sql =
    "SELECT s.remote_lsn FROM pg_replication_origin_status s
       JOIN pg_replication_origin o ON o.roident = s.local_id
      WHERE o.roname = (SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n2_n1')";
my $n2_origin = scalar_query(2, $origin_sql);
like($n2_origin, qr{^[0-9A-F]+/[0-9A-F]+$}, "n2's subscription origin is at $n2_origin");
ok(poll_query_until('sb1', $origin_sql, $n2_origin, 30),
   "the standby's subscription origin matches n2's")
    or diag('standby origin: ' . scalar_query('sb1', $origin_sql));

# ---------------------------------------------------------------------------
note('switchover: n2 stops, the standby is promoted');
# ---------------------------------------------------------------------------
stop_node(2);
promote_standby('sb1');
ok(poll_query_until('sb1', "SELECT pg_is_in_recovery()", 'f', 30), 'the standby is promoted');

# Spock's supervisor only starts the managers once the server is out of
# recovery; a restart makes that deterministic rather than waiting on its
# retry interval.
stop_standby('sb1');
start_standby('sb1');
ok(poll_query_until('sb1', "SELECT status FROM spock.sub_show_status('sub_n2_n1')",
                    'replicating', 60),
   'the promoted node resumed the subscription');

# New traffic proves the subscription is live, and gives the apply worker a
# reason to have asked the provider for a start position.
psql_or_bail(1, "INSERT INTO history SELECT g, 99, 'after' FROM generate_series(1, 10) g;
                 INSERT INTO keyed SELECT 99000 + g, 99 FROM generate_series(1, 10) g");
$n1_rows = scalar_query(1, "SELECT count(*) FROM history");
ok(poll_query_until('sb1', "SELECT count(*) FROM history WHERE batch = 99", '10', 60),
   'the promoted node received the new history rows');
# The keyed insert is the last commit; once it is here, so is anything the
# provider replayed before it.
ok(poll_query_until('sb1', "SELECT count(*) FROM keyed WHERE batch = 99", '10', 60),
   'the promoted node received the new keyed rows');

is(scalar_query('sb1', "SELECT count(*) || ' rows / ' || count(*) - count(DISTINCT (id, batch))
                        || ' duplicates' FROM history"),
   "${n1_rows}rows/0duplicates", "the promoted node holds every history row exactly once ($n1_rows rows, 0 duplicates)");
is(scalar_query('sb1', "SELECT count(*) FROM keyed"), scalar_query(1, "SELECT count(*) FROM keyed"),
   'the keyed table matches too');
is(scalar_query('sb1', "SELECT count(*) FROM spock.exception_log"), '0',
   'nothing was logged as an exception');

destroy_cluster('teardown');
done_testing();
