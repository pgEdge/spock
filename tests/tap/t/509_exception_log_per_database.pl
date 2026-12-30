#!/usr/bin/env perl
#
# 509_exception_log_per_database.pl - one shared exception-log entry per database and subscription
#
# tier: daily
#
# Every database of a node has its own apply worker and replication slot,
# and operators commonly name the subscription the same in each.  The
# per-worker entry in the shared SpockExceptionLog array is keyed by
# database and subscription name; before that, it was looked up by name
# only, so two workers used one entry, which holds local_tuple, a pointer
# into the heap of whichever process stored it.  An injection point drives
# the interleaving: worker A (db1) replays a transaction whose UPDATE finds
# no row and parks right before it reads local_tuple for its exception_log
# row; worker B (db2) applies an ordinary UPDATE, storing its own tuple
# pointer in its entry; A resumes.  A must log the missing row with no
# local tuple and must not crash on B's pointer.  Needs a server built with
# injection points and the injection_points module; skipped otherwise.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(
    create_cluster destroy_cluster psql_or_bail psql_port psql_port_or_bail
    set_guc node_port node_conninfo get_test_config
    log_offset log_since pg_bin
);

my $POINT = 'spock-apply-exception-log-before-local-tuple';

{
    my $pkglibdir = `"@{[pg_bin()]}/pg_config" --pkglibdir`;
    my $sharedir  = `"@{[pg_bin()]}/pg_config" --sharedir`;
    chomp($pkglibdir, $sharedir);
    plan skip_all => 'server built without injection points'
        unless -e "$pkglibdir/injection_points.so" || -e "$pkglibdir/injection_points.dylib";
    plan skip_all => 'injection_points extension not available'
        unless -f "$sharedir/extension/injection_points.control";
}

create_cluster(2, 'two-node cluster');

my $config = get_test_config();
my $db1    = $config->{db_name};
my $db2    = 'regression2';
my ($p1, $p2) = (node_port(1), node_port(2));

# SQL in one database of one node; returns the trimmed output, '' on error.
sub dbq {
    my ($port, $db, $sql) = @_;
    my ($rc, $out) = psql_port($port, $sql, db => $db);
    $out =~ s/^\s+|\s+$//g;
    return $rc == 0 ? $out : '';
}

sub dbq_ok {
    my ($port, $db, $sql) = @_;
    return psql_port_or_bail($port, $sql, db => $db);
}

sub poll {
    my ($port, $db, $sql, $expected, $secs) = @_;
    for (1 .. $secs * 2) {
        return 1 if dbq($port, $db, $sql) eq $expected;
        select(undef, undef, undef, 0.5);
    }
    return 0;
}

note('a second database with its own spock node on both nodes');
for my $n (1, 2) {
    psql_or_bail($n, "CREATE DATABASE $db2");
}
for my $p ($p1, $p2) {
    dbq_ok($p, $db2, "CREATE EXTENSION spock");
}
(my $conn1_db2 = node_conninfo(1)) =~ s/dbname=$db1/dbname=$db2/;
(my $conn2_db2 = node_conninfo(2)) =~ s/dbname=$db1/dbname=$db2/;
dbq_ok($p1, $db2, "SELECT spock.node_create('n1', '$conn1_db2')");
dbq_ok($p2, $db2, "SELECT spock.node_create('n2', '$conn2_db2')");

set_guc(2, 'spock.exception_behaviour', 'transdiscard');

for my $db ($db1, $db2) {
    dbq_ok($p1, $db, "SET spock.enable_ddl_replication = off; " .
                     "CREATE TABLE vt (id int PRIMARY KEY, v text); " .
                     "SELECT spock.repset_add_table('default', 'vt')");
    dbq_ok($p2, $db, "CREATE TABLE vt (id int PRIMARY KEY, v text)");
}

note('the same subscription name in both databases');
for my $db ($db1, $db2) {
    my $prov = $db eq $db1 ? node_conninfo(1) : $conn1_db2;
    dbq_ok($p2, $db, "SELECT spock.sub_create('sub_n1_n2', '$prov', " .
                     "ARRAY['default', 'default_insert_only'], false, false)");
    ok(poll($p2, $db, "SELECT status FROM spock.sub_show_status() WHERE subscription_name = 'sub_n1_n2'",
            'replicating', 30),
        "sub_n1_n2 replicating in $db");
}
for my $db ($db1, $db2) {
    dbq_ok($p1, $db, "INSERT INTO vt SELECT g, 'seed' FROM generate_series(1, 3) g");
    ok(poll($p2, $db, "SELECT count(*) FROM vt", '3', 30), "seed rows replicated in $db");
}

note('worker A parks in its exception path while worker B stores a local tuple');
# injection_points lives in db1 of n2; attachments are cluster-wide.
dbq_ok($p2, $db1, "CREATE EXTENSION injection_points");
dbq_ok($p2, $db1, "DELETE FROM vt WHERE id = 1");
dbq_ok($p2, $db1, "TRUNCATE spock.exception_log");
my $off = log_offset(2);
dbq_ok($p2, $db1, "SELECT injection_points_attach('$POINT', 'wait')");

dbq_ok($p1, $db1, "UPDATE vt SET v = 'upd' WHERE id = 1");
ok(poll($p2, $db1, "SELECT count(*) FROM pg_stat_activity WHERE wait_event = '$POINT'", '1', 60),
    'worker A is parked after the subtransaction error');

dbq_ok($p1, $db2, "UPDATE vt SET v = 'b' WHERE id = 2");
ok(poll($p2, $db2, "SELECT v FROM vt WHERE id = 2", 'b', 30),
    'worker B applied its UPDATE while A was parked');

dbq_ok($p2, $db1, "SELECT injection_points_wakeup('$POINT')");
ok(poll($p2, $db1, "SELECT count(*) FROM pg_stat_activity WHERE wait_event = '$POINT'", '0', 30),
    'worker A left the park point');
# Not dbq_ok: if worker A crashed the server this must fail quietly so the
# checks below report it.
dbq($p2, $db1, "SELECT injection_points_detach('$POINT')");

note('worker A logged its own exception');
ok(poll($p2, $db1, "SELECT count(*) FROM spock.exception_log WHERE table_name = 'vt'", '1', 90),
    'the missing-row exception was logged exactly once');
unlike(log_since(2, $off), qr/terminated by signal/,
    'worker A did not crash dereferencing another worker\'s tuple pointer');
is(dbq($p2, $db1, "SELECT count(*) FROM spock.exception_log WHERE table_name = 'vt' AND local_tup IS NULL"),
   '1', 'the missing-row exception was logged without a local tuple');

# The second database's subscription is not dropped by the harness.
dbq($p2, $db2, "SELECT spock.sub_drop('sub_n1_n2')");
destroy_cluster('teardown');
done_testing();
