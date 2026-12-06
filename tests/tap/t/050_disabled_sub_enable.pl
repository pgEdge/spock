use strict;
use warnings;
use Test::More;
use lib '.';
use SpockTest qw(
    create_cluster destroy_cluster
    get_test_config scalar_query psql_or_bail system_or_bail
    poll_query_until wait_for_sub_status wait_for_pg_ready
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
#
# A second cluster covers a forwarding subscription that is still applying
# its last change when the slotless subscription is enabled (needs
# --enable-injection-points; skipped otherwise).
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

# --- A forwarding worker moves the origin while the slot is checked -----------
#
# n2 subscribes to n3 with forward_origins, and n3 subscribes to n1, so n1's
# changes reach n2 through n3 and move the origin of n2's disabled direct
# subscription to n1, after each such change commits.  sub_disable() does not
# wait for the forwarding worker, so the direct subscription can be enabled
# while that worker finishes one last n1 change.  If the direct worker reads
# its origin at 0/0 after that change committed but before the origin moved,
# and then creates a slot, every n1 change after it that the forwarder did
# not apply is skipped without a word.  The direct worker has to wait for
# the forwarder to finish moving the origin and read it again.
#
# The forwarder is held between its last commit and the origin move at
# 'spock-forward-advance-stall', and the direct worker after its origin read
# at 'spock-slot-check-stall', so the order does not depend on timing.
#
# The same has to hold for a forwarded transaction that is still being
# applied when the slot is checked: the direct worker waits for it to end.
# The second part holds the forwarder in the middle of one at
# 'spock-insert-conflict-stall'.

SKIP: {
    my $pg_bin = $config->{pg_bin};
    my $pkglibdir = `"$pg_bin/pg_config" --pkglibdir`;
    chomp $pkglibdir;
    my $configure = `"$pg_bin/pg_config" --configure`;
    skip "forwarding race case needs a server built with "
       . "--enable-injection-points and its injection_points module", 1
        unless $configure =~ /--enable-injection-points/
            && (-e "$pkglibdir/injection_points.so"
                || -e "$pkglibdir/injection_points.dylib");

    create_cluster(3, 'Create 3-node cluster for the forwarding race');
    $config = get_test_config();
    my $datadir2 = $config->{node_datadirs}->[1];
    my $log_file = $config->{log_file};

    open(my $conf, '>>', "$datadir2/postgresql.conf")
        or die "Cannot open $datadir2/postgresql.conf: $!";
    print $conf "shared_preload_libraries='spock,injection_points'\n";
    close($conf);
    system_or_bail("$pg_bin/pg_ctl", '-D', $datadir2, '-w', '-m', 'fast', 'stop');
    system("$pg_bin/postgres -D $datadir2 >> '$log_file' 2>&1 &");
    ok(wait_for_pg_ready($config->{host}, $config->{node_ports}->[1], $pg_bin, 30),
       'n2 restarted with injection_points preloaded');
    psql_or_bail(2, "CREATE EXTENSION injection_points");

    psql_or_bail($_, "CREATE TABLE public.t50f (id int PRIMARY KEY, v text)")
        for (1, 2, 3);

    my $dsn = sub {
        my ($i) = @_;
        return "host=$config->{host} dbname=$config->{db_name} "
             . "port=$config->{node_ports}->[$i - 1] user=$config->{db_user} "
             . "password=$config->{db_password}";
    };

    psql_or_bail(3,
        "SELECT spock.sub_create('sub_n3_n1', '" . $dsn->(1) . "', $repsets, "
      . "false, false)");
    psql_or_bail(2,
        "SELECT spock.sub_create(subscription_name := 'sub_n2_n1', "
      . "provider_dsn := '" . $dsn->(1) . "', replication_sets := $repsets, "
      . "synchronize_structure := false, synchronize_data := false, "
      . "enabled := false)");
    psql_or_bail(2,
        "SELECT spock.sub_create('sub_n2_n3', '" . $dsn->(3) . "', $repsets, "
      . "false, false, ARRAY['all'])");
    ok(wait_for_sub_status(3, 'sub_n3_n1', 'replicating', 60),
       'n3 subscription to n1 is replicating');
    ok(wait_for_sub_status(2, 'sub_n2_n3', 'replicating', 60),
       'forwarding n2 subscription to n3 is replicating');

    my $slotf = scalar_query(2,
        "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n2_n1'");
    my $origin_lsn_q =
        "SELECT coalesce(pg_replication_origin_progress('$slotf', false), '0/0')";

    my $wait_in = sub {
        my ($point) = @_;
        return poll_query_until(2,
            "SELECT count(*) > 0 FROM pg_stat_activity "
          . "WHERE application_name LIKE 'spock apply %' "
          . "AND wait_event = '$point'",
            't', 60);
    };

    # The forwarder commits its last n1 change and is held before it moves
    # the origin.
    psql_or_bail(2,
        "SELECT injection_points_attach('spock-forward-advance-stall', 'wait')");
    psql_or_bail(1, "INSERT INTO public.t50f VALUES (1, 'forwarded')");
    ok($wait_in->('spock-forward-advance-stall'),
       'forwarding worker is held after committing the n1 change');
    is(scalar_query(2, "SELECT count(*) FROM public.t50f WHERE id = 1"), '1',
       'the forwarded row is on n2');
    is(scalar_query(2, $origin_lsn_q), '0/0',
       'origin of the direct subscription is still at 0/0');

    # Stopped in the catalog, but its worker has not finished that change.
    psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n3')");

    # The forwarder will not apply this one: only a slot made before it
    # could carry it to n2.
    psql_or_bail(1, "INSERT INTO public.t50f VALUES (2, 'after the last forwarded')");
    ok(poll_query_until(3, "SELECT count(*) FROM public.t50f WHERE id = 2", '1', 30),
       'second n1 row reached n3');

    psql_or_bail(2,
        "SELECT injection_points_attach('spock-slot-check-stall', 'wait')");
    my $offf = log_offset(2);
    psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1', true)");
    ok($wait_in->('spock-slot-check-stall'),
       'direct worker is held after reading its origin at 0/0');

    # Let the direct worker go on while the forwarder is still held.  It must
    # not make a slot now.
    psql_or_bail(2, "SELECT injection_points_detach('spock-slot-check-stall')");
    psql_or_bail(2, "SELECT injection_points_wakeup('spock-slot-check-stall')");
    my $waiting = qr/waiting for a worker that forwards changes from other nodes to finish with origin "\Q$slotf\E"/;
    for (1 .. 300) {
        last if log_since(2, $offf) =~ $waiting || slot_count($slotf) ne '0';
        select(undef, undef, undef, 0.1);
    }
    like(log_since(2, $offf), $waiting,
         'direct worker waits for the forwarding worker to move the origin');
    is(slot_count($slotf), '0',
       'no slot is made while the forwarding worker is running');

    # The forwarder moves the origin, which lets the direct worker go on.
    psql_or_bail(2, "SELECT injection_points_detach('spock-forward-advance-stall')");
    psql_or_bail(2, "SELECT injection_points_wakeup('spock-forward-advance-stall')");

    ok(wait_for_log(2, qr/origin "\Q$slotf\E" was moved to [0-9A-F]+\/[0-9A-F]+ by a forwarding worker, not creating the slot/,
                    $offf, 60),
       'direct worker sees the origin the forwarder moved');
    ok(wait_for_log(2, qr/replication slot "\Q$slotf\E" does not exist(?! on the provider)/,
                    $offf, 60),
       'direct worker reports the missing slot');
    is(slot_count($slotf), '0', 'no slot is made after the origin moved');
    unlike(log_since(2, $offf), qr/\Q$slotf\E" does not exist on the provider, creating it/,
           'direct worker does not try to create the slot');
    isnt(scalar_query(2, $origin_lsn_q), '0/0',
         'origin of the direct subscription was moved by the forwarder');
    is(scalar_query(2, "SELECT count(*) FROM public.t50f WHERE id = 2"), '0',
       'the n1 row the forwarder did not apply is not on n2');

    # Second part: start over with a new direct subscription at 0/0, and let
    # the forwarder catch up first while no direct subscription exists.
    psql_or_bail(2, "SELECT spock.sub_drop('sub_n2_n1')");
    psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n3', true)");
    ok(poll_query_until(2, "SELECT count(*) FROM public.t50f WHERE id = 2", '1', 60),
       'forwarder applies the second n1 row once enabled again');
    psql_or_bail(2,
        "SELECT spock.sub_create(subscription_name := 'sub_n2_n1', "
      . "provider_dsn := '" . $dsn->(1) . "', replication_sets := $repsets, "
      . "synchronize_structure := false, synchronize_data := false, "
      . "enabled := false)");
    is(scalar_query(2, $origin_lsn_q), '0/0',
       'origin of the new direct subscription is at 0/0');

    # The forwarder is held in the middle of applying an n1 change.
    psql_or_bail(2,
        "SELECT injection_points_attach('spock-insert-conflict-stall', 'wait')");
    psql_or_bail(1, "INSERT INTO public.t50f VALUES (3, 'in flight')");
    ok($wait_in->('spock-insert-conflict-stall'),
       'forwarding worker is held inside the n1 change');
    # immediate: the worker has its SIGTERM before it is let go.
    psql_or_bail(2, "SELECT spock.sub_disable('sub_n2_n3', true)");

    psql_or_bail(2,
        "SELECT injection_points_attach('spock-slot-check-stall', 'wait')");
    $offf = log_offset(2);
    psql_or_bail(2, "SELECT spock.sub_enable('sub_n2_n1', true)");
    ok($wait_in->('spock-slot-check-stall'),
       'new direct worker is held after reading its origin at 0/0');
    psql_or_bail(2, "SELECT injection_points_detach('spock-slot-check-stall')");
    psql_or_bail(2, "SELECT injection_points_wakeup('spock-slot-check-stall')");
    for (1 .. 300) {
        last if log_since(2, $offf) =~ $waiting || slot_count($slotf) ne '0';
        select(undef, undef, undef, 0.1);
    }
    like(log_since(2, $offf), $waiting,
         'direct worker waits for the forwarded transaction in flight');
    is(slot_count($slotf), '0',
       'no slot is made while the forwarded transaction is in flight');

    # Stopped by the disable, the forwarder drops the change without
    # committing it, so nothing was applied and the slot is made.
    psql_or_bail(2, "SELECT injection_points_detach('spock-insert-conflict-stall')");
    psql_or_bail(2, "SELECT injection_points_wakeup('spock-insert-conflict-stall')");
    ok(poll_query_until(1,
        "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$slotf'",
        '1', 60),
       'slot is made once the forwarder has let go of the origin');
    ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 60),
       'new direct subscription is replicating');
    psql_or_bail(1, "INSERT INTO public.t50f VALUES (4, 'after the slot')");
    ok(poll_query_until(2, "SELECT count(*) FROM public.t50f WHERE id = 4", '1', 30),
       'n1 row written after the slot reaches n2');
    is(scalar_query(2, "SELECT count(*) FROM public.t50f WHERE id = 3"), '0',
       'the dropped forwarded change is not on n2');

    destroy_cluster('Destroy forwarding race cluster');
}

done_testing();
