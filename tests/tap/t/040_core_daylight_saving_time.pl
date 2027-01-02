#!/usr/bin/env perl
#
# 040_core_daylight_saving_time.pl - replication across a daylight saving time change
#
# tier: weekly
#
# Commit timestamps, apply_delay and the progress tracking all read the
# system clock, so a node whose wall clock jumps across a daylight saving
# time change must keep replicating and keep honouring a delayed
# subscription.  The test moves the system clock itself: it sets the time
# zone to America/Los_Angeles, the clock to the day before the 2016 fall
# transition, creates the cluster there, replicates rows through a plain
# and a delayed subscription, then moves the clock to the day after the
# transition and asserts both subscriptions still replicate and that the
# delayed one still waits its apply_delay.
#
# Changing the clock needs timedatectl and root or passwordless sudo; the
# test skips without them and restores the time zone and NTP on exit.

use strict;
use warnings;
use lib 't';
use Test::More;
use Time::HiRes qw(time);
use SpockTest qw(create_cluster destroy_cluster psql_or_bail scalar_query
                 sub_create sync_nodes wait_for_row wait_for_sub_status);

chomp(my $timedatectl = `command -v timedatectl 2>/dev/null`);
plan skip_all => 'timedatectl not found; the test changes the system clock' unless $timedatectl;

my @SUDO;
if ($> != 0) {
    plan skip_all => 'changing the system clock needs root or passwordless sudo'
        unless system("sudo -n $timedatectl status >/dev/null 2>&1") == 0;
    @SUDO = ('sudo', '-n');
}

sub timedatectl {
    my @args = @_;
    return system(@SUDO, $timedatectl, @args) == 0;
}

# Remember the host's settings and restore them whatever happens.
chomp(my $saved_tz  = `$timedatectl show -p Timezone --value 2>/dev/null`);
chomp(my $saved_ntp = `$timedatectl show -p NTP --value 2>/dev/null`);
END {
    if ($timedatectl) {
        timedatectl('set-timezone', $saved_tz) if $saved_tz;
        timedatectl('set-ntp', $saved_ntp eq 'yes' ? 'true' : 'false') if $saved_ntp;
    }
}

my $BEFORE = '2016-11-05 06:40:00';    # PDT, the day before the fall transition
my $AFTER  = '2016-11-06 06:40:00';    # PST, the day after it

note('clock before the transition');
ok(timedatectl('set-timezone', 'America/Los_Angeles'), 'time zone set to America/Los_Angeles');
ok(timedatectl('set-ntp', 'false'), 'NTP switched off so the clock stays where it is put');
ok(timedatectl('set-time', $BEFORE), "system clock set to $BEFORE");

# The cluster starts with the moved clock, so every timestamp it records
# comes from the 2016 side of the transition.
create_cluster(2, 'two-node cluster');
is(scalar_query(1, "SELECT to_char(now() AT TIME ZONE 'America/Los_Angeles', 'YYYY-MM-DD')"), '2016-11-05',
   'the node sees the moved clock');

psql_or_bail(1, "SELECT spock.repset_create('delay')");
psql_or_bail(1, "CREATE TABLE public.plain_rows (id int PRIMARY KEY, written_at timestamptz DEFAULT now())");
psql_or_bail(1, "CREATE TABLE public.delayed_rows (id int PRIMARY KEY, written_at timestamptz DEFAULT now())");
psql_or_bail(1, "SELECT spock.repset_remove_table('default', 'delayed_rows')");
psql_or_bail(1, "SELECT spock.repset_add_table('delay', 'delayed_rows')");
psql_or_bail(2, "CREATE TABLE public.plain_rows (id int PRIMARY KEY, written_at timestamptz DEFAULT now())");
psql_or_bail(2, "CREATE TABLE public.delayed_rows (id int PRIMARY KEY, written_at timestamptz DEFAULT now())");

sub_create(2, 'sub_plain', 1, repsets => ['default'], sync_structure => 0, sync_data => 0);
sub_create(2, 'sub_delayed', 1, repsets => ['delay'], sync_structure => 0, sync_data => 0,
           extra => "apply_delay := '2 seconds'::interval");

note('replication before the transition');
psql_or_bail(1, "INSERT INTO plain_rows (id) VALUES (1)");
ok(sync_nodes(1, 2), 'a plain row replicates before the transition');
my $t0 = time();
psql_or_bail(1, "INSERT INTO delayed_rows (id) VALUES (1)");
ok(wait_for_row(2, 'delayed_rows', 'id = 1', 60), 'a delayed row replicates before the transition');
cmp_ok(time() - $t0, '>=', 2, 'and arrived no earlier than its apply_delay');

note('clock after the transition');
ok(timedatectl('set-time', $AFTER), "system clock set to $AFTER");
is(scalar_query(1, "SELECT to_char(now() AT TIME ZONE 'America/Los_Angeles', 'YYYY-MM-DD')"), '2016-11-06',
   'the node sees the clock past the transition');
ok(wait_for_sub_status(2, 'sub_plain', 'replicating', 60), 'the plain subscription is replicating after the jump');
ok(wait_for_sub_status(2, 'sub_delayed', 'replicating', 60), 'the delayed subscription is replicating after the jump');

psql_or_bail(1, "INSERT INTO plain_rows (id) VALUES (2)");
ok(sync_nodes(1, 2, undef, 120), 'a plain row replicates after the transition');
is(scalar_query(2, "SELECT count(*) FROM plain_rows"), '2', 'both plain rows are on n2');
$t0 = time();
psql_or_bail(1, "INSERT INTO delayed_rows (id) VALUES (2)");
ok(wait_for_row(2, 'delayed_rows', 'id = 2', 120), 'a delayed row replicates after the transition');
cmp_ok(time() - $t0, '>=', 2, 'and still waited its apply_delay');
is(scalar_query(2, "SELECT written_at > (SELECT written_at FROM delayed_rows WHERE id = 1) FROM delayed_rows WHERE id = 2"),
   't', 'the row written after the transition carries the later timestamp');
is(scalar_query(2, "SELECT count(*) FROM spock.exception_log"), '0', 'the clock change produced no exception');

destroy_cluster('teardown');
done_testing();
