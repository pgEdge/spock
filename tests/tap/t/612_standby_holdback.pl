#!/usr/bin/env perl
#
# 612_standby_holdback.pl - commits are held back for the provider's physical standbys
#
# tier: pr
#
# With spock.pg_standby_slot_names set, the output plugin sends a commit to
# a subscriber only once the physical standbys streaming through the named
# slots have flushed it, so that a failover to one of them cannot lose a
# transaction a subscriber already has.  spock.standby_slots_min_confirmed
# says how many of the named slots must confirm: all of them by default,
# any N of them when set, none when 0.  A walsender whose own slot is named
# does not wait, a slot that does not exist is named in a warning once, and
# a name listed twice counts once.  On PostgreSQL 17 and later a failover
# slot already waits for synchronized_standby_slots, and the plugin says so
# when the spock setting adds nothing to it.
#
# n2 subscribes to n1, which has two physical standbys.  With both up a
# row replicates; with one down the default holds the row, any one of them
# lets it through, and the standby coming back releases it.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster create_standby stop_standby
                 start_standby pg_major psql_or_bail scalar_query sub_create
                 set_guc reset_guc poll_query_until wait_for_row log_offset
                 log_matches wait_for_log);

create_cluster(2, 'two nodes');
psql_or_bail(1, "CREATE TABLE holdback_t (id int PRIMARY KEY)");
sub_create(2, 'sub_n2_n1', 1);
my $slot = scalar_query(2,
    "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n2_n1'");

my $next = 1;
sub insert_row {
    my $id = $next++;
    psql_or_bail(1, "INSERT INTO holdback_t VALUES ($id)");
    return $id;
}
sub arrived {
    my ($id, $timeout) = @_;
    return wait_for_row(2, 'holdback_t', "id = $id", $timeout);
}

ok(arrived(insert_row(), 30), 'a row replicates without any standby');

# ---------------------------------------------------------------------------
note('two physical standbys, each through its own slot');
# ---------------------------------------------------------------------------
create_standby(1, name => 'sb1');
create_standby(1, name => 'sb2');
ok(poll_query_until(1, "SELECT count(*) FROM pg_replication_slots
                        WHERE slot_name IN ('sb1', 'sb2') AND active", '2', 60),
   'both standbys stream from n1');

set_guc(1, 'spock.pg_standby_slot_names', 'sb1,sb2');
ok(arrived(insert_row(), 60), 'a row replicates with both standbys confirming');

# ---------------------------------------------------------------------------
note('one standby down');
# ---------------------------------------------------------------------------
stop_standby('sb2');
ok(poll_query_until(1, "SELECT NOT active FROM pg_replication_slots WHERE slot_name = 'sb2'",
                    't', 30),
   'sb2 is down');
my $held = insert_row();
# The row must not arrive; ten seconds is many times what a release takes.
ok(!arrived($held, 10), 'with all standbys required, the row is held back while sb2 is down');

set_guc(1, 'spock.standby_slots_min_confirmed', '1');
ok(arrived($held, 60), 'with one standby required, the held row goes through');
ok(arrived(insert_row(), 60), 'and replication keeps going while sb2 is down');

set_guc(1, 'spock.standby_slots_min_confirmed', '0');
ok(arrived(insert_row(), 60), 'with min_confirmed 0 nothing is held back');

# A walsender whose own slot is named need not wait for anything: the
# commit is being sent to that slot.
set_guc(1, 'spock.pg_standby_slot_names', "sb2,$slot", no_reload => 1);
reset_guc(1, 'spock.standby_slots_min_confirmed');
ok(arrived(insert_row(), 60), "the walsender of '$slot' does not wait when its own slot is named");

# ---------------------------------------------------------------------------
note('the standby comes back and all are required again');
# ---------------------------------------------------------------------------
set_guc(1, 'spock.pg_standby_slot_names', 'sb1,sb2');
start_standby('sb2');
ok(poll_query_until(1, "SELECT active FROM pg_replication_slots WHERE slot_name = 'sb2'",
                    't', 30),
   'sb2 streams again');
ok(arrived(insert_row(), 60), 'a row replicates once sb2 has caught up');

# ---------------------------------------------------------------------------
note('a named slot that does not exist');
# ---------------------------------------------------------------------------
my $log_off = log_offset(1);
set_guc(1, 'spock.pg_standby_slot_names', 'sb1,sb2,no_such_slot', no_reload => 1);
set_guc(1, 'spock.standby_slots_min_confirmed', '2');
ok(arrived(insert_row(), 60), 'two of three named slots confirm, the third missing');
my $missing_re =
    qr/replication slot "no_such_slot" named in spock\.pg_standby_slot_names does not exist/;
ok(wait_for_log(1, $missing_re, $log_off, 30), 'the missing slot is named in a warning');

# A reload with the same value is not a change: the slot stays missing and
# is not named again.  One walsender on n1 serves n2, so one warning.
psql_or_bail(1, "SELECT pg_reload_conf()");
ok(arrived(insert_row(), 60), 'a row replicates after a reload with no change');
ok(arrived(insert_row(), 60), 'and another');
is(log_matches(1, $missing_re, $log_off), 1, 'the missing slot is warned about once');

# ---------------------------------------------------------------------------
note('a name listed twice counts once');
# ---------------------------------------------------------------------------
# With the default of -1, "sb1,sb1,sb2" needs sb1 and sb2.  Counted per
# entry it would need three confirmations from two slots and never reach
# them.
set_guc(1, 'spock.pg_standby_slot_names', 'sb1,sb1,sb2', no_reload => 1);
reset_guc(1, 'spock.standby_slots_min_confirmed');
ok(arrived(insert_row(), 60), 'a repeated name does not hold replication');

# ---------------------------------------------------------------------------
note('next to synchronized_standby_slots');
# ---------------------------------------------------------------------------
SKIP: {
    skip 'synchronized_standby_slots exists on PostgreSQL 17 and later', 5
        if pg_major() < 17;
    # The core setting already waits for every slot it names before a
    # failover slot's commit is sent, so the spock setting adds nothing to
    # it and the walsender says so, once per configuration.
    # The list is the same as the repeated one above once deduplicated,
    # and the report is made on a change, so clear it first.
    reset_guc(1, 'spock.pg_standby_slot_names');
    ok(arrived(insert_row(), 60), 'a row replicates with no slot named');
    $log_off = log_offset(1);
    set_guc(1, 'synchronized_standby_slots', 'sb1,sb2', no_reload => 1);
    set_guc(1, 'spock.pg_standby_slot_names', 'sb1,sb2');
    ok(arrived(insert_row(), 60), 'a row replicates with both settings naming both slots');
    my $advisory_re = qr/spock\.pg_standby_slot_names adds nothing while synchronized_standby_slots names the same slots/;
    ok(wait_for_log(1, $advisory_re, $log_off, 30), 'the walsender reports that the spock setting adds nothing');
    ok(arrived(insert_row(), 60), 'and another row');
    is(log_matches(1, $advisory_re, $log_off), 1, 'the report is made once');
    reset_guc(1, 'synchronized_standby_slots');
}

reset_guc(1, 'spock.pg_standby_slot_names');
destroy_cluster('teardown');
done_testing();
