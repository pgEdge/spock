use strict;
use warnings;
use Test::More;
use lib '.';
use lib 't';
use SpockTest qw(
    create_cluster destroy_cluster
    get_test_config scalar_query psql_or_bail
    poll_query_until wait_for_sub_status
);

# =============================================================================
# Test 050: a subscription created disabled, then enabled
# =============================================================================
# spock.sub_create(enabled := false) takes no sync and creates no slot on the
# provider; the add-node procedure (samples/Z0DAN) creates the slot itself
# before it enables the subscription.  A user who just enabled such a
# subscription used to get an apply worker that failed every few seconds on
# "replication slot ... does not exist".  spock.sub_enable() now fails
# instead, with the way to create the slot, and leaves the subscription
# disabled.
#
#   n2 <- n1: create disabled, enable: refused, no slot made.  A slot with
#             the wrong plugin is refused too.  Create the slot as the hint
#             says, enable again: rows replicate.
#   n3 <- n1: slot made by hand first, as add-node does: it is used as is.
#   n2 <- n1 again: once the origin has moved, a lost slot is left for the
#             worker to report; the enable goes through.
# =============================================================================

create_cluster(3, 'Create 3-node cluster');

my $config = get_test_config();
my $repsets = "ARRAY['default', 'default_insert_only', 'ddl_sql']";

sub dsn {
    my ($node) = @_;
    return "host=$config->{host} dbname=$config->{db_name} "
         . "port=$config->{node_ports}->[$node - 1] user=$config->{db_user} "
         . "password=$config->{db_password}";
}

sub create_disabled_sub {
    my ($node, $name, $provider) = @_;
    psql_or_bail($node,
        "SELECT spock.sub_create(subscription_name := '$name', "
      . "provider_dsn := '" . dsn($provider) . "', "
      . "replication_sets := $repsets, "
      . "synchronize_structure := false, synchronize_data := false, "
      . "enabled := false)");
}

sub slot_name {
    my ($node, $sub) = @_;
    return scalar_query($node,
        "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = '$sub'");
}

sub slot_count {
    my ($node, $slot) = @_;
    return scalar_query($node,
        "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$slot'");
}

sub sub_enabled {
    my ($node, $sub) = @_;
    return scalar_query($node,
        "SELECT sub_enabled FROM spock.subscription WHERE sub_name = '$sub'");
}

# Run a statement and return what psql printed, errors included.  Dies if
# the statement fails, unless $may_fail is set.
sub psql_with_messages {
    my ($node, $sql, $may_fail) = @_;
    my $port = $config->{node_ports}->[$node - 1];
    my $out = `$config->{pg_bin}/psql -X -p $port -d $config->{db_name} -t -c "$sql" 2>&1`;
    die "psql failed on node $node: $out" if $? != 0 && !$may_fail;
    return $out;
}

psql_or_bail($_, "CREATE TABLE public.t50 (id int PRIMARY KEY, v text)")
    for (1, 2, 3);

# --- n2 <- n1: refused, then enabled once the slot exists --------------------

create_disabled_sub(2, 'sub_n2_n1', 1);
my $slot2 = slot_name(2, 'sub_n2_n1');
is(slot_count(1, $slot2), '0', 'no slot on n1 while the n2 subscription is disabled');

my $out = psql_with_messages(2, "SELECT spock.sub_enable('sub_n2_n1', true)", 1);
like($out, qr/ERROR:.*replication slot "\Q$slot2\E" does not exist on provider "n1"/,
     'sub_enable fails when the provider has no slot');
like($out, qr/HINT:.*pg_create_logical_replication_slot\('\Q$slot2\E', 'spock_output'\)/,
     'the hint gives the way to create the slot');
is(slot_count(1, $slot2), '0', 'sub_enable created no slot on n1');
is(sub_enabled(2, 'sub_n2_n1'), 'f', 'the subscription stays disabled');

# The worker could not use this slot, so it is refused as well.
psql_or_bail(1,
    "SELECT pg_create_logical_replication_slot('$slot2', 'test_decoding')");
$out = psql_with_messages(2, "SELECT spock.sub_enable('sub_n2_n1', true)", 1);
like($out, qr/ERROR:.*replication slot "\Q$slot2\E" on provider "n1" cannot be used/,
     'sub_enable fails when the slot has the wrong plugin');
is(sub_enabled(2, 'sub_n2_n1'), 'f', 'the subscription still stays disabled');
psql_or_bail(1, "SELECT pg_drop_replication_slot('$slot2')");

psql_or_bail(1,
    "SELECT pg_create_logical_replication_slot('$slot2', 'spock_output')");
# Decoded only from the slot made above.
psql_or_bail(1, "INSERT INTO public.t50 VALUES (1, 'after slot, before enable')");

psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1', true)");
is(sub_enabled(2, 'sub_n2_n1'), 't', 'sub_enable goes through once the slot exists');
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 60),
   'n2 subscription is replicating');
ok(poll_query_until(2, "SELECT count(*) FROM public.t50 WHERE id = 1", '1', 30),
   'row written between slot creation and enable reaches n2');

# --- n3 <- n1: slot made by hand first, as add-node does ---------------------

create_disabled_sub(3, 'sub_n3_n1', 1);
my $slot3 = slot_name(3, 'sub_n3_n1');
psql_or_bail(1,
    "SELECT pg_create_logical_replication_slot('$slot3', 'spock_output')");
psql_or_bail(1, "INSERT INTO public.t50 VALUES (2, 'after slot, before enable')");

psql_or_bail(3, "SELECT spock.sub_enable('sub_n3_n1', true)");
ok(wait_for_sub_status(3, 'sub_n3_n1', 'replicating', 60),
   'n3 subscription is replicating');
ok(poll_query_until(3, "SELECT count(*) FROM public.t50 WHERE id = 2", '1', 30),
   'row written between slot creation and enable reaches n3');

# --- n2 <- n1 again: a lost slot after the origin moved ----------------------

ok(poll_query_until(2,
       "SELECT pg_replication_origin_progress('$slot2', false) > '0/0'", 't', 30),
   'the n2 origin has moved');
psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1', true)");
ok(poll_query_until(1,
       "SELECT count(*) FROM pg_replication_slots "
     . "WHERE slot_name = '$slot2' AND NOT active", '1', 30),
   'n2 subscription let go of its slot');
psql_or_bail(1, "SELECT pg_drop_replication_slot('$slot2')");

# The worker reports the lost slot; sub_enable does not check again.
psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1', true)");
is(sub_enabled(2, 'sub_n2_n1'), 't',
   'sub_enable goes through once the origin has moved');
is(slot_count(1, $slot2), '0', 'no new slot on n1');
psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1', true)");

destroy_cluster('Destroy 3-node cluster');
done_testing();
