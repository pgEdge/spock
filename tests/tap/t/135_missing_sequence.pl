use strict;
use warnings;
use Test::More;
use lib '.';
use SpockTest qw(create_cluster destroy_cluster get_test_config
                 psql_or_bail wait_for_sub_status poll_query_until
                 log_offset wait_for_log);

create_cluster(2, 'Create 2-node sequence cluster');

my $config = get_test_config();
my $p1 = $config->{node_ports}->[0];
my $conn = "host=$config->{host} dbname=$config->{db_name} port=$p1 " .
           "user=$config->{db_user} password=$config->{db_password}";

my @modes = qw(discard transdiscard sub_disable);
for my $node (1, 2) {
    psql_or_bail($node, "CREATE SEQUENCE present_seq");
    psql_or_bail($node, "CREATE TABLE after_seq (mode text PRIMARY KEY)");
}
for my $mode (@modes) {
    psql_or_bail(1, "CREATE SEQUENCE missing_$mode");
}

psql_or_bail(2, "SELECT spock.sub_create('sub_seq', '$conn', ARRAY['default'], false, false)");
ok(wait_for_sub_status(2, 'sub_seq', 'replicating', 30), 'subscription started');

for my $mode (@modes) {
    psql_or_bail(2, "ALTER SYSTEM SET spock.exception_behaviour = $mode");
    psql_or_bail(2, "SELECT pg_reload_conf()");
    ok(poll_query_until(2, 'SHOW spock.exception_behaviour', $mode, 30), "$mode configured");

    my $offset = log_offset(2);
    psql_or_bail(1, "SELECT spock.repset_add_seq('default', 'missing_$mode', true)");
    psql_or_bail(1, "INSERT INTO after_seq VALUES ('$mode')");
    ok(wait_for_log(2, qr/WARNING:.*sequence public[.]missing_$mode does not exist/, $offset, 10),
       "$mode warns about the missing sequence");
    ok(poll_query_until(2, "SELECT count(*) FROM after_seq WHERE mode = '$mode'", '1', 10),
       "$mode applies the following transaction");
}

psql_or_bail(1, "SELECT setval('present_seq', 42)");
psql_or_bail(1, "SELECT spock.repset_add_seq('default', 'present_seq', true)");
ok(poll_query_until(2, "SELECT last_value FROM present_seq", '42', 10),
   'existing sequence still receives the queued value');

destroy_cluster();
done_testing();
