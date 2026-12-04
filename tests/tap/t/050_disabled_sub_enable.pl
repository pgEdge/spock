use strict;
use warnings;
use Test::More;
use lib '.';
use SpockTest qw(
    create_cluster destroy_cluster
    get_test_config scalar_query psql_or_bail
    poll_query_until wait_for_sub_status
    log_offset log_since wait_for_log
);

# =============================================================================
# Test 050: a subscription created disabled and enabled later
# =============================================================================
# spock.sub_create(enabled := false) takes no data or structure sync and
# creates no slot on the provider; the add-node procedure (samples/Z0DAN)
# creates the slot itself before it enables the subscription.  A user who
# just enables such a subscription used to get an apply worker that failed
# every few seconds on "replication slot ... does not exist" and never
# replicated.  The apply worker must now create the missing slot when it
# first starts, while a slot that already exists (the add-node case) must be
# used as it is, not dropped and created again.
#
#   n2 subscribes to n1: plain create-disabled-then-enable.
#   n3 subscribes to n1: slot created by hand first, as add-node does.
#   n2 again: once it has applied changes, a lost slot is an error and is
#   not replaced, since a new slot would skip what was written in between.
#   n2 subscribes to n3: a lost origin is an error too, not a reason to make
#   a slot.
#   n3 subscribes to n2: a hand-made slot moves the origin at first start,
#   so losing that slot before anything is applied is reported too.
# =============================================================================

create_cluster(3, 'Create 3-node cluster');

my $config = get_test_config();
my $n1_dsn = "host=$config->{host} dbname=$config->{db_name} "
           . "port=$config->{node_ports}->[0] user=$config->{db_user} "
           . "password=$config->{db_password}";
my $repsets = "ARRAY['default', 'default_insert_only', 'ddl_sql']";

psql_or_bail($_, "CREATE TABLE public.t50 (id int PRIMARY KEY, v text)")
    for (1, 2, 3);

sub create_disabled_sub {
    my ($node, $name) = @_;
    psql_or_bail($node,
        "SELECT spock.sub_create(subscription_name := '$name', "
      . "provider_dsn := '$n1_dsn', replication_sets := $repsets, "
      . "synchronize_structure := false, synchronize_data := false, "
      . "enabled := false)");
}

sub slot_count {
    my ($slot, $node) = @_;
    return scalar_query($node // 1,
        "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$slot'");
}

# --- Plain user: create disabled, then enable ---------------------------------

create_disabled_sub(2, 'sub_n2_n1');
my $slot2 = scalar_query(2,
    "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n2_n1'");
is(slot_count($slot2), '0', 'no slot on n1 while the n2 subscription is disabled');

# Written while the subscription is disabled and has no slot.  Without a data
# sync nothing can carry this row over, so it is expected to stay on n1 only.
psql_or_bail(1, "INSERT INTO public.t50 VALUES (1, 'before enable, no slot')");

psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1', true)");
# The status was already 'r' before enable, so wait for the slot first.
ok(poll_query_until(1,
    "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$slot2'",
    '1', 60),
   'enabling the n2 subscription created its slot on n1');
ok(poll_query_until(2,
    "SELECT sync_status FROM spock.local_sync_status "
  . "JOIN spock.subscription ON sub_id = sync_subid "
  . "WHERE sub_name = 'sub_n2_n1' AND sync_relname IS NULL",
    'r', 60),
   'n2 subscription sync status is ready');
ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 60),
   'n2 subscription is replicating after enable');

psql_or_bail(1, "INSERT INTO public.t50 VALUES (2, 'after enable')");
ok(poll_query_until(2, "SELECT count(*) FROM public.t50 WHERE id = 2", '1', 30),
   'row written on n1 after enable reaches n2');
is(scalar_query(2, "SELECT count(*) FROM public.t50 WHERE id = 1"), '0',
   'row written before the slot existed is not copied (no data sync)');

# --- Add-node style: slot made before enable -----------------------------------

create_disabled_sub(3, 'sub_n3_n1');
my $slot3 = scalar_query(3,
    "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n3_n1'");
is(slot_count($slot3), '0', 'no slot on n1 while the n3 subscription is disabled');
psql_or_bail(1,
    "SELECT pg_create_logical_replication_slot('$slot3', 'spock_output')");

# Decoded only if the subscription streams from the slot made above.  Had the
# slot been dropped and made again at enable, this row would be lost.
psql_or_bail(1, "INSERT INTO public.t50 VALUES (3, 'after slot, before enable')");

psql_or_bail(3, "SELECT spock.sub_enable('sub_n3_n1', true)");
ok(wait_for_sub_status(3, 'sub_n3_n1', 'replicating', 60),
   'n3 subscription is replicating after enable');
ok(poll_query_until(3, "SELECT count(*) FROM public.t50 WHERE id = 3", '1', 30),
   'row written after the hand-made slot and before enable reaches n3');
is(scalar_query(3, "SELECT count(*) FROM public.t50 WHERE id IN (1, 2)"), '0',
   'rows written before the hand-made slot are not copied to n3');

# --- Slot lost after the subscription applied changes ---------------------------

psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n1', true)");
ok(poll_query_until(1,
    "SELECT count(*) FROM pg_replication_slots "
  . "WHERE slot_name = '$slot2' AND NOT active",
    '1', 60),
   'n2 subscription slot is idle after disable');
psql_or_bail(1, "SELECT pg_drop_replication_slot('$slot2')");

my $off2 = log_offset(2);
psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1', true)");
ok(wait_for_log(2, qr/replication slot "\Q$slot2\E" does not exist(?! on the provider)/, $off2, 60),
   'n2 apply worker reports the lost slot');
is(slot_count($slot2), '0', 'lost slot is not created again');
unlike(log_since(2, $off2), qr/does not exist on the provider, creating it/,
       'n2 apply worker does not try to create the lost slot');

# --- Origin lost before enable -------------------------------------------------

my $n3_dsn = "host=$config->{host} dbname=$config->{db_name} "
           . "port=$config->{node_ports}->[2] user=$config->{db_user} "
           . "password=$config->{db_password}";
psql_or_bail(2,
    "SELECT spock.sub_create(subscription_name := 'sub_n2_n3', "
  . "provider_dsn := '$n3_dsn', replication_sets := $repsets, "
  . "synchronize_structure := false, synchronize_data := false, "
  . "enabled := false)");
my $slot23 = scalar_query(2,
    "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n2_n3'");
psql_or_bail(2, "SELECT pg_replication_origin_drop('$slot23')");

my $off23 = log_offset(2);
psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n3', true)");
ok(wait_for_log(2, qr/replication origin "\Q$slot23\E" does not exist/, $off23, 60),
   'n2 apply worker reports the lost origin');
is(slot_count($slot23, 3), '0', 'no slot is created on n3 for a lost origin');
unlike(log_since(2, $off23), qr/\Q$slot23\E" does not exist on the provider, creating it/,
       'n2 apply worker does not try to create a slot for a lost origin');

# --- Hand-made slot lost before anything is applied ----------------------------

my $n2_dsn = "host=$config->{host} dbname=$config->{db_name} "
           . "port=$config->{node_ports}->[1] user=$config->{db_user} "
           . "password=$config->{db_password}";
psql_or_bail(3,
    "SELECT spock.sub_create(subscription_name := 'sub_n3_n2', "
  . "provider_dsn := '$n2_dsn', replication_sets := $repsets, "
  . "synchronize_structure := false, synchronize_data := false, "
  . "enabled := false)");
my $slot32 = scalar_query(3,
    "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n3_n2'");
psql_or_bail(2,
    "SELECT pg_create_logical_replication_slot('$slot32', 'spock_output')");

my $off32 = log_offset(3);
psql_or_bail(3, "SELECT spock.sub_enable('sub_n3_n2', true)");
ok(wait_for_log(3, qr/moved origin "\Q$slot32\E" to the position/, $off32, 60),
   'n3 apply worker moves the origin to the hand-made slot');
isnt(scalar_query(3,
    "SELECT coalesce(pg_replication_origin_progress('$slot32', false), '0/0')"),
     '0/0',
   'origin of the n3 subscription is off 0/0');

psql_or_bail(3, "SELECT spock.sub_disable('sub_n3_n2', true)");
ok(poll_query_until(2,
    "SELECT count(*) FROM pg_replication_slots "
  . "WHERE slot_name = '$slot32' AND NOT active",
    '1', 60),
   'n3 subscription slot on n2 is idle after disable');
psql_or_bail(2, "SELECT pg_drop_replication_slot('$slot32')");

$off32 = log_offset(3);
psql_or_bail(3, "SELECT spock.sub_enable('sub_n3_n2', true)");
ok(wait_for_log(3, qr/replication slot "\Q$slot32\E" does not exist(?! on the provider)/,
                $off32, 60),
   'n3 apply worker reports the lost hand-made slot');
is(slot_count($slot32, 2), '0', 'lost hand-made slot is not created again');
unlike(log_since(3, $off32), qr/\Q$slot32\E" does not exist on the provider, creating it/,
       'n3 apply worker does not try to create the lost hand-made slot');

destroy_cluster('Destroy cluster');
done_testing();
