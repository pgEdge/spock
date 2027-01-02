#!/usr/bin/env perl
#
# 601_slot_enable_failover.pl - spock.slot_enable_failover() marks old slots
#
# tier: pr
#
# PostgreSQL 17 and later copy a logical slot to a physical standby only
# when the slot's failover flag is set.  Slots spock 6 creates carry the
# flag; slots made by earlier releases do not, and there is no SQL to set
# it afterwards.  spock.slot_enable_failover() turns the flag on for every
# persistent spock_output slot that lacks it and returns how many it
# changed.  It skips slots of other plugins and slots that already have the
# flag, it does nothing on a standby, and it needs a superuser.  On
# PostgreSQL 16 and older the flag does not exist and the function says so.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster create_standby pg_major pg_bin
                 psql psql_or_bail psql_fails scalar_query sub_create
                 poll_query_until);

create_cluster(2, 'two nodes');

# ---------------------------------------------------------------------------
note('the function exists and runs');
# ---------------------------------------------------------------------------
my ($rc, $out, $err) = psql(1, "SELECT spock.slot_enable_failover()");
is($rc, 0, 'slot_enable_failover() runs on a node without slots');

if (pg_major() < 17) {
    is($out, '0', 'it enables nothing on PostgreSQL 16 and older');
    like($err, qr/requires PostgreSQL 17 or newer/,
         'and says that slot failover needs PostgreSQL 17');
    destroy_cluster('teardown');
    done_testing();
    exit 0;
}

is($out, '0', 'with no slot there is nothing to enable');

# ---------------------------------------------------------------------------
note('a slot without the flag gets it');
# ---------------------------------------------------------------------------
# The fifth argument of pg_create_logical_replication_slot() is failover.
psql_or_bail(1, "SELECT pg_create_logical_replication_slot('old_release_slot',
                    'spock_output', false, false, false)");
is(scalar_query(1, "SELECT failover FROM pg_replication_slots
                    WHERE slot_name = 'old_release_slot'"),
   'f', 'a slot made the old way has failover off');

($rc, $out, $err) = psql(1, "SELECT spock.slot_enable_failover()");
is($out, '1', 'slot_enable_failover() enables one slot');
like($err, qr/enabled failover on replication slot "old_release_slot"/,
     'and names the slot in a NOTICE');
is(scalar_query(1, "SELECT failover FROM pg_replication_slots
                    WHERE slot_name = 'old_release_slot'"),
   't', 'the slot now has failover on');

($rc, $out) = psql(1, "SELECT spock.slot_enable_failover()");
is($out, '0', 'a second call finds nothing left to enable');

# ---------------------------------------------------------------------------
note('slots that are not spock subscriber slots are left alone');
# ---------------------------------------------------------------------------
my $pkglibdir = `"@{[pg_bin()]}/pg_config" --pkglibdir`;
chomp $pkglibdir;
my $has_test_decoding = grep { -e "$pkglibdir/test_decoding.$_" } qw(so dylib dll);
SKIP: {
    skip 'test_decoding is not installed', 2 unless $has_test_decoding;
    psql_or_bail(1, "SELECT pg_create_logical_replication_slot('other_plugin_slot',
                        'test_decoding', false, false, false)");
    ($rc, $out) = psql(1, "SELECT spock.slot_enable_failover()");
    is($out, '0', 'a slot of another output plugin is not counted');
    is(scalar_query(1, "SELECT failover FROM pg_replication_slots
                        WHERE slot_name = 'other_plugin_slot'"),
       'f', 'and keeps failover off');
    psql_or_bail(1, "SELECT pg_drop_replication_slot('other_plugin_slot')");
}

# A temporary slot lives as long as the session that made it, so the call
# runs in that session.
($rc, $out) = psql(1, "SELECT pg_create_logical_replication_slot('temp_slot',
                           'spock_output', true, false, false);
                       SELECT spock.slot_enable_failover()");
like($out, qr/^0$/m, 'a temporary slot is not counted');

# ---------------------------------------------------------------------------
note('a subscription slot already carries the flag');
# ---------------------------------------------------------------------------
sub_create(2, 'sub_n2_n1', 1);
my $sub_slot = scalar_query(2,
    "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n2_n1'");
ok(poll_query_until(1, "SELECT failover AND active FROM pg_replication_slots
                        WHERE slot_name = '$sub_slot'", 't', 30),
   'the subscription slot is active and created with failover on');
($rc, $out, $err) = psql(1, "SELECT spock.slot_enable_failover()");
is($out, '0', 'so slot_enable_failover() has nothing to do for it');
unlike($err, qr/is active/, 'and does not report it as active');

# ---------------------------------------------------------------------------
note('only a superuser on a primary');
# ---------------------------------------------------------------------------
# The function is revoked from PUBLIC; even granted, it insists on a superuser.
psql_or_bail(1, "CREATE ROLE slot_reader LOGIN;
                 GRANT USAGE ON SCHEMA spock TO slot_reader;
                 GRANT EXECUTE ON FUNCTION spock.slot_enable_failover() TO slot_reader");
psql_fails(1, "SET ROLE slot_reader; SELECT spock.slot_enable_failover()",
           qr/must be superuser to call spock.slot_enable_failover/,
           'a non-superuser cannot call it');

create_standby(1, name => 'sb1');
($rc, $out, $err) = psql('sb1', "SELECT spock.slot_enable_failover()");
is($rc, 0, 'the call succeeds on a standby');
is($out, '0', 'but enables nothing there');
like($err, qr/not enabling slot failover on a standby server/,
     'and says that failover is enabled on the primary only');

psql_or_bail(1, "SELECT pg_drop_replication_slot('old_release_slot')");
destroy_cluster('teardown');
done_testing();
