#!/usr/bin/env perl
#
# 600_slot_guc_failover_slots.pl - the settings of the failover slot worker
#
# tier: pr
#
# The spock_failover_slots worker copies the primary's logical slots to a
# physical standby and the output plugin holds commits back for physical
# standbys.  Both are driven by settings: spock.failover_slots_naptime and
# spock.failover_slots_feedback_naptime say how often the worker passes,
# spock.synchronize_slot_names which slots it copies, spock.drop_extra_slots
# whether it removes copies the primary no longer has,
# spock.failover_slots_recreate_invalidated whether it recreates an
# invalidated copy, spock.failover_slots_database where it decodes, and
# spock.primary_dsn how it reaches the primary; spock.pg_standby_slot_names
# and spock.standby_slots_min_confirmed drive the hold-back.
#
# The settings exist on every PostgreSQL version, including PG18 where the
# worker itself is replaced by native slot synchronization.  This test
# checks each setting's default, unit, bounds and context, that a reload
# applies a new value, that out-of-range and badly formed values are
# rejected, and that spock.settings hides the password in spock.primary_dsn.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(pg_major create_cluster destroy_cluster psql_or_bail psql_fails
                 scalar_query query_rows set_guc reset_guc poll_query_until);

create_cluster(1, 'one node');

sub setting_of {
    my ($name, $col) = @_;
    $col //= 'setting';
    return scalar_query(1, "SELECT $col FROM pg_settings WHERE name = '$name'");
}

# ---------------------------------------------------------------------------
note('every failover slot setting is defined');
# ---------------------------------------------------------------------------
my @names = qw(spock.failover_slots_naptime spock.failover_slots_feedback_naptime
               spock.synchronize_slot_names spock.drop_extra_slots
               spock.failover_slots_recreate_invalidated
               spock.failover_slots_database spock.primary_dsn
               spock.pg_standby_slot_names spock.standby_slots_min_confirmed);
my $defined = scalar_query(1,
    "SELECT count(*) FROM pg_settings WHERE name IN ("
    . join(', ', map { "'$_'" } @names) . ")");
is($defined, scalar(@names), 'all ' . scalar(@names) . ' failover slot settings are defined');

# ---------------------------------------------------------------------------
note('defaults');
# ---------------------------------------------------------------------------
# pg_settings reports an interval in its base unit, milliseconds.
is(setting_of('spock.failover_slots_naptime', 'boot_val'), '1000',
   'failover_slots_naptime defaults to 1000 ms');
is(setting_of('spock.failover_slots_feedback_naptime', 'boot_val'), '10000',
   'failover_slots_feedback_naptime defaults to 10000 ms');
is(setting_of('spock.synchronize_slot_names', 'boot_val'), 'name_like:%%',
   'synchronize_slot_names defaults to every slot');
is(setting_of('spock.drop_extra_slots', 'boot_val'), 'on',
   'drop_extra_slots defaults to on');
is(setting_of('spock.failover_slots_recreate_invalidated', 'boot_val'), 'on',
   'failover_slots_recreate_invalidated defaults to on');
is(setting_of('spock.failover_slots_database', 'boot_val'), '',
   'failover_slots_database defaults to empty');
is(setting_of('spock.primary_dsn', 'boot_val'), '',
   'primary_dsn defaults to empty, so primary_conninfo is used');
is(setting_of('spock.pg_standby_slot_names', 'boot_val'), '',
   'pg_standby_slot_names defaults to empty');
is(setting_of('spock.standby_slots_min_confirmed', 'boot_val'), '-1',
   'standby_slots_min_confirmed defaults to -1, all named slots');

# ---------------------------------------------------------------------------
note('units, bounds and context');
# ---------------------------------------------------------------------------
# The two naptimes are defined by near-identical calls; assert each on its
# own rather than assume the second inherited the first's properties.
for my $g (qw(failover_slots_naptime failover_slots_feedback_naptime)) {
    is(setting_of("spock.$g", 'unit'), 'ms', "$g is in milliseconds");
    is(setting_of("spock.$g", "min_val || '/' || max_val"), '1/3600000',
       "$g allows 1 ms to 1 hour");
    is(setting_of("spock.$g", 'context'), 'sighup',
       "$g is reloadable, no restart needed");
}
is(setting_of('spock.standby_slots_min_confirmed', "min_val || '/' || max_val"),
   '-1/100', 'standby_slots_min_confirmed allows -1 to 100');
is(setting_of('spock.failover_slots_database', 'context'), 'postmaster',
   'failover_slots_database needs a restart');
for my $g (qw(synchronize_slot_names drop_extra_slots
              failover_slots_recreate_invalidated primary_dsn
              pg_standby_slot_names standby_slots_min_confirmed)) {
    is(setting_of("spock.$g", 'context'), 'sighup', "$g is reloadable");
}

# ---------------------------------------------------------------------------
note('a new value takes effect on reload');
# ---------------------------------------------------------------------------
set_guc(1, 'spock.failover_slots_naptime', '5s');
ok(poll_query_until(1, "SELECT current_setting('spock.failover_slots_naptime')",
                    '5s', 30),
   'failover_slots_naptime is 5 s after the reload');
is(setting_of('spock.failover_slots_naptime'), '5000',
   'and pg_settings shows it as 5000 ms');

# The floor is 1 ms, not 1 s: a subsecond value is accepted.
set_guc(1, 'spock.failover_slots_naptime', '500ms');
ok(poll_query_until(1, "SELECT current_setting('spock.failover_slots_naptime')",
                    '500ms', 30),
   'a subsecond failover_slots_naptime is accepted');

set_guc(1, 'spock.standby_slots_min_confirmed', '2');
ok(poll_query_until(1, "SELECT current_setting('spock.standby_slots_min_confirmed')",
                    '2', 30),
   'standby_slots_min_confirmed changes on reload');

# ---------------------------------------------------------------------------
note('out-of-range values are rejected');
# ---------------------------------------------------------------------------
psql_fails(1, "ALTER SYSTEM SET spock.failover_slots_naptime = '2h'",
           qr/outside the valid range|invalid value/i,
           'failover_slots_naptime rejects 2 h, above the 1 hour maximum');
psql_fails(1, "ALTER SYSTEM SET spock.failover_slots_naptime = '0ms'",
           qr/outside the valid range|invalid value/i,
           'failover_slots_naptime rejects 0 ms, below the 1 ms minimum');
psql_fails(1, "ALTER SYSTEM SET spock.failover_slots_feedback_naptime = '0ms'",
           qr/outside the valid range|invalid value/i,
           'failover_slots_feedback_naptime rejects 0 ms');
psql_fails(1, "ALTER SYSTEM SET spock.standby_slots_min_confirmed = 101",
           qr/outside the valid range/i,
           'standby_slots_min_confirmed rejects 101');
psql_fails(1, "ALTER SYSTEM SET spock.standby_slots_min_confirmed = -2",
           qr/outside the valid range/i,
           'standby_slots_min_confirmed rejects -2');

# ---------------------------------------------------------------------------
note('slot name lists');
# ---------------------------------------------------------------------------
# Both lists are checked as identifier lists when they are set.
psql_fails(1, q{ALTER SYSTEM SET spock.pg_standby_slot_names = 'sb1,"sb2'},
           qr/List syntax is invalid/,
           'pg_standby_slot_names rejects an unbalanced quote');
psql_fails(1, q{ALTER SYSTEM SET spock.synchronize_slot_names = 'a,,b'},
           qr/List syntax is invalid/,
           'synchronize_slot_names rejects an empty list item');
set_guc(1, 'spock.pg_standby_slot_names', 'sb1, sb2');
ok(poll_query_until(1, "SELECT current_setting('spock.pg_standby_slot_names')",
                    'sb1,sb2', 30),
   'pg_standby_slot_names takes a list of slot names');
set_guc(1, 'spock.synchronize_slot_names', 'name_like:spk_%, plugin:spock_output');
ok(poll_query_until(1, "SELECT current_setting('spock.synchronize_slot_names')",
                    'name_like:spk_%,plugin:spock_output', 30),
   'synchronize_slot_names takes name_like and plugin filters');

# ---------------------------------------------------------------------------
note('spock.settings hides the password in primary_dsn');
# ---------------------------------------------------------------------------
set_guc(1, 'spock.primary_dsn', 'host=primary dbname=regression password=hunter2');
ok(poll_query_until(1, "SELECT current_setting('spock.primary_dsn') LIKE '%hunter2%'",
                    't', 30),
   'primary_dsn holds the connection string as given');
my $shown = scalar_query(1,
    "SELECT setting FROM spock.settings WHERE name = 'spock.primary_dsn'");
unlike($shown, qr/hunter2/, 'spock.settings does not show the password');
like($shown, qr/password=\*+/, 'spock.settings shows the password masked');
is(scalar_query(1,
    "SELECT count(*) FROM spock.settings WHERE name IN ('hot_standby_feedback',
            'sync_replication_slots', 'synchronous_standby_names')"),
   (pg_major() >= 17 ? '3' : '2'),
   'spock.settings lists the core standby settings replication depends on');

# ---------------------------------------------------------------------------
note('back to the defaults');
# ---------------------------------------------------------------------------
for my $g (qw(failover_slots_naptime standby_slots_min_confirmed
              pg_standby_slot_names synchronize_slot_names primary_dsn)) {
    reset_guc(1, "spock.$g");
}
ok(poll_query_until(1,
    "SELECT current_setting('spock.failover_slots_naptime') = '1s'
        AND current_setting('spock.pg_standby_slot_names') = ''
        AND current_setting('spock.synchronize_slot_names') = 'name_like:%%'",
    't', 30),
   'the settings are back at their defaults after a reset');

destroy_cluster('teardown');
done_testing();
