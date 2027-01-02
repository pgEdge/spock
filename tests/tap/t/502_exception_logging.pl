#!/usr/bin/env perl
#
# 502_exception_logging.pl - the three values of spock.exception_logging
#
# tier: pr
#
# spock.exception_logging selects what reaches spock.exception_log when an
# operation fails: all and discard record the failed operation and, under
# transdiscard and sub_disable, every other operation of the discarded
# transaction; none records no operation at all.  The test drives a
# three-row INSERT transaction whose middle row fails under each logging
# value combined with discard, transdiscard and sub_disable, and asserts the
# rows logged, that the data outcome does not depend on the logging value,
# and that the SUB_DISABLE marker row with the skip LSN is written even
# under none so the subscription can still be recovered.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(
    create_cluster destroy_cluster psql_or_bail scalar_query set_guc
    sub_create sync_nodes wait_for_exception_log wait_for_sub_status
    sub_skip_failed_xact wait_for_log
);

create_cluster(2, 'two-node cluster');

psql_or_bail(1, q{
    SET spock.enable_ddl_replication = off;
    CREATE TABLE logged (id int PRIMARY KEY, name text UNIQUE);
    SELECT spock.repset_add_table('default', 'logged');
});
psql_or_bail(2, "CREATE TABLE logged (id int PRIMARY KEY, name text UNIQUE)");

sub_create(2, 'sub_n1_n2', 1, sync_structure => 0, sync_data => 0);
psql_or_bail(1, "INSERT INTO logged VALUES (0, 'seed')");
ok(sync_nodes(1, 2), 'a clean transaction replicates before any exception');

is(scalar_query(2, "SHOW spock.exception_logging"), 'all',
    'exception_logging defaults to all');

my $next = 1;

# One failing transaction under ($behaviour, $logging): rows $a, $a+1,
# $a+2 where the middle row collides with a subscriber-only row.  Returns
# the first id and the ids logged, in command order.
sub failing_transaction {
    my ($behaviour, $logging) = @_;
    my $a = $next;
    $next += 3;
    set_guc(2, 'spock.exception_behaviour', $behaviour);
    set_guc(2, 'spock.exception_logging', $logging);
    psql_or_bail(2, "TRUNCATE spock.exception_log");
    sync_nodes(1, 2);
    psql_or_bail(2, "INSERT INTO logged VALUES ($a + 100, 'clash$a')");
    psql_or_bail(1, "INSERT INTO logged VALUES ($a, 'ok$a'), ($a + 1, 'clash$a'), ($a + 2, 'ok' || ($a + 2))");
    return $a;
}

sub logged_ids {
    return scalar_query(2,
        "SELECT string_agg(e->>'value', ',' ORDER BY command_counter) " .
        "FROM spock.exception_log, jsonb_array_elements(remote_new_tup) e " .
        "WHERE table_name = 'logged' AND e->>'attname' = 'id'");
}

sub applied_ids {
    my ($a) = @_;
    return scalar_query(2,
        "SELECT string_agg(id::text, ',' ORDER BY id) FROM logged " .
        "WHERE id BETWEEN $a AND $a + 2");
}

for my $logging ('all', 'discard') {
    note("exception_logging = $logging under discard");
    my $a = failing_transaction('discard', $logging);
    ok(wait_for_exception_log(2, "table_name = 'logged'"), "$logging/discard: the failed row is logged");
    ok(sync_nodes(1, 2), "$logging/discard: replication continues");
    is(logged_ids(), $a + 1, "$logging/discard: only the failed row is logged");
    is(applied_ids($a), "$a," . ($a + 2), "$logging/discard: the other rows are applied");

    note("exception_logging = $logging under transdiscard");
    $a = failing_transaction('transdiscard', $logging);
    ok(wait_for_exception_log(2, "table_name = 'logged'"), "$logging/transdiscard: the transaction is logged");
    ok(sync_nodes(1, 2), "$logging/transdiscard: replication continues");
    is(logged_ids(), join(',', $a .. $a + 2), "$logging/transdiscard: every row of the transaction is logged");
    is(applied_ids($a), '', "$logging/transdiscard: no row is applied");
}

note('exception_logging = none under discard');
my $a = failing_transaction('discard', 'none');
ok(sync_nodes(1, 2), 'none/discard: replication continues');
ok(wait_for_log(2, qr/caught initial exception - \[SQLSTATE 23505\]/, 0),
    'none/discard: the server log still reports the exception');
is(applied_ids($a), "$a," . ($a + 2), 'none/discard: the failed row is still skipped and the others applied');
is(scalar_query(2, "SELECT count(*) FROM spock.exception_log"), '0',
    'none/discard: nothing is written to exception_log');

note('exception_logging = none under transdiscard');
$a = failing_transaction('transdiscard', 'none');
ok(sync_nodes(1, 2), 'none/transdiscard: replication continues');
is(applied_ids($a), '', 'none/transdiscard: the transaction is still discarded');
is(scalar_query(2, "SELECT count(*) FROM spock.exception_log"), '0',
    'none/transdiscard: nothing is written to exception_log');
ok(scalar_query(2,
       "SELECT count(*) >= 1 FROM spock.events WHERE event_type = 'transaction_discarded'"),
   'none/transdiscard: spock.events still records the discarded transaction');

note('exception_logging = none under sub_disable');
$a = failing_transaction('sub_disable', 'none');
ok(wait_for_sub_status(2, 'sub_n1_n2', 'disabled'), 'none/sub_disable: the subscription is disabled');
is(applied_ids($a), '', 'none/sub_disable: no row is applied');
is(scalar_query(2, "SELECT count(*) FROM spock.exception_log WHERE operation <> 'SUB_DISABLE'"),
   '0', 'none/sub_disable: no operation row is written');
is(scalar_query(2, "SELECT count(*) FROM spock.exception_log WHERE operation = 'SUB_DISABLE'"),
   '1', 'none/sub_disable: the SUB_DISABLE marker row with the skip LSN is still written');
ok(sub_skip_failed_xact(2, 'sub_n1_n2') ne '',
    'none/sub_disable: the subscription recovers from the marker row');
my $after = $next++;
psql_or_bail(1, "INSERT INTO logged VALUES ($after, 'after')");
ok(sync_nodes(1, 2) && scalar_query(2, "SELECT count(*) FROM logged WHERE id = $after") eq '1',
    'none/sub_disable: the next transaction is applied');

note('exception_logging = all under sub_disable');
$a = failing_transaction('sub_disable', 'all');
ok(wait_for_sub_status(2, 'sub_n1_n2', 'disabled'), 'all/sub_disable: the subscription is disabled');
is(logged_ids(), join(',', $a .. $a + 2), 'all/sub_disable: every row of the transaction is logged');
is(scalar_query(2, "SELECT count(*) FROM spock.exception_log WHERE operation = 'SUB_DISABLE'"),
   '1', 'all/sub_disable: one SUB_DISABLE marker row');
ok(sub_skip_failed_xact(2, 'sub_n1_n2') ne '', 'all/sub_disable: the subscription recovers');

destroy_cluster('teardown');
done_testing();
