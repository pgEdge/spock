use strict;
use warnings;
use Test::More;
use lib '.';
use lib 't';
use SpockTest qw(create_cluster cross_wire destroy_cluster system_or_bail
                 get_test_config scalar_query psql_or_bail);

# Group slots in a two-node mesh.
#
# The group slot of a node follows the slowest subscription slot on that
# node.  This test checks, with replication running both ways:
#   - each node makes its own group slot and advances it with the peer,
#   - a group with no changes does not rewrite its state at every tick,
#   - a second subscription to the same peer does not break the tick,
#   - a peer that is down blocks the slot with stale_progress, and the slot
#     moves again when the peer is back,
#   - a slot that the server invalidated is reported and can be repaired,
#   - with the feature off the worker stops, spock.drop_group_slot() removes
#     the slot and its state, and turning the feature on starts a new slot.

my $config   = get_test_config();
my $pg_bin   = $config->{pg_bin};
my $datadirs = $config->{node_datadirs};
my $ports    = $config->{node_ports};
my $host     = $config->{host};
my $dbname   = $config->{db_name};
my $db_user  = $config->{db_user};
my $db_pass  = $config->{db_password};

# Poll a scalar query until it returns $want.  Returns the last value seen.
sub poll_scalar
{
	my ($node, $sql, $want, $timeout) = @_;
	$timeout //= 60;
	my $val = '';
	for (1 .. $timeout)
	{
		$val = scalar_query($node, $sql);
		return $val if defined $val && $val eq $want;
		sleep(1);
	}
	return $val;
}

sub set_guc
{
	my ($node, $name, $value) = @_;
	psql_or_bail($node, "ALTER SYSTEM SET $name = '$value'");
	psql_or_bail($node, "SELECT pg_reload_conf()");
}

create_cluster(2, 'Create 2-node cluster');
cross_wire(2, [ 'n1', 'n2' ], 'Cross-wire n1 and n2');

psql_or_bail(1, "CREATE TABLE gs_t (id int PRIMARY KEY, v text)");
is( poll_scalar(2, "SELECT count(*) FROM pg_class WHERE relname = 'gs_t'", '1'),
	'1',
	'table reached n2');

for my $n (1, 2)
{
	set_guc($n, 'spock.group_slots_worker_interval', '1');
	set_guc($n, 'spock.group_slots_progress_staleness_timeout', '8');
	set_guc($n, 'spock.group_slots_enabled', 'on');
}

# Each node has its own slot, under its own name.
for my $n (1, 2)
{
	is( poll_scalar($n, "SELECT slot_present FROM spock.group_slot_status()", 't'),
		't',
		"n$n: group slot created");
}
my $slot1 = scalar_query(1, "SELECT spock.local_group_slot_name()");
my $slot2 = scalar_query(2, "SELECT spock.local_group_slot_name()");
isnt($slot1, $slot2, 'the two nodes use different group slot names');

# The peer is a required member, with fresh progress.
is( poll_scalar(1,
		"SELECT required_members || '/' || stale_members FROM spock.group_slot_status()",
		'1/0'),
	'1/0',
	'n1: one required member, not stale');

# With changes flowing, the group slot follows the subscription slot.  The
# insert fills more than one WAL segment, so the slot is moved at once and
# not at the next once-a-minute move.
my $before_insert = scalar_query(1, "SELECT pg_current_wal_lsn()");
psql_or_bail(1, "INSERT INTO gs_t SELECT g, repeat('x', 200) FROM generate_series(1, 100000) g");
is( poll_scalar(1,
		"SELECT confirmed_flush_lsn > '$before_insert'::pg_lsn + 16 * 1024 * 1024 FROM pg_replication_slots WHERE slot_name = '$slot1'",
		't'),
	't',
	'n1: group slot advanced with the replicated changes');
is( scalar_query(1,
		"SELECT g.confirmed_flush_lsn <= s.confirmed_flush_lsn "
	  . "FROM pg_replication_slots g, pg_replication_slots s "
	  . "WHERE g.slot_name = '$slot1' AND s.slot_name LIKE 'spk\\_%' AND s.plugin = 'spock_output'"),
	't',
	'n1: group slot is not ahead of the subscription slot');
is(scalar_query(1, "SELECT blocked_reason IS NULL FROM spock.group_slot_status()"),
	't', 'n1: not blocked');

# The tick writes its state only when something changed.  Without that the
# row would be rewritten at every tick, which is once a second here.
my %versions;
for (1 .. 10)
{
	$versions{ scalar_query(1, "SELECT xmin FROM spock.group_slot_state") } = 1;
	sleep(1);
}
cmp_ok(scalar(keys %versions), '<=', 5,
	'the state row is not rewritten at every tick');

# A second subscription to the same peer gives two rows for that peer; the
# tick must still work, and the peer is still one member.
psql_or_bail(2, "SELECT spock.repset_create('gs_extra')");
psql_or_bail(1,
	"SELECT spock.sub_create('sub_n1_n2_extra', "
	  . "'host=$host dbname=$dbname port=$ports->[1] user=$db_user password=$db_pass', "
	  . "ARRAY['gs_extra'], false, false)");
is( poll_scalar(1,
		"SELECT count(*) FROM spock.subscription s JOIN spock.node n ON n.node_id = s.sub_origin WHERE n.node_name = 'n2'",
		'2'),
	'2',
	'n1 has two subscriptions to n2');
sleep(3);
my $before_second = scalar_query(1, "SELECT pg_current_wal_lsn()");
psql_or_bail(1, "INSERT INTO gs_t SELECT g, repeat('s', 200) FROM generate_series(200001, 300000) g");
is( poll_scalar(1,
		"SELECT confirmed_flush_lsn > '$before_second'::pg_lsn + 16 * 1024 * 1024 FROM pg_replication_slots WHERE slot_name = '$slot1'",
		't'),
	't',
	'n1: the tick works with two subscriptions to one peer');
is( scalar_query(1, "SELECT count(*) FROM spock.group_slot_member_progress"),
	'1', 'n1: one progress row for the peer');
psql_or_bail(1, "SELECT spock.sub_drop('sub_n1_n2_extra')");

# A peer that is down: its progress goes stale and the slot stops, however
# much WAL this node writes.
system_or_bail("$pg_bin/pg_ctl", '-D', $datadirs->[1], '-w', '-m', 'fast', 'stop');
is( poll_scalar(1, "SELECT blocked_reason FROM spock.group_slot_status()",
		'stale_progress'),
	'stale_progress',
	'n1: blocked while the peer is down');
my $held = scalar_query(1,
	"SELECT confirmed_flush_lsn FROM pg_replication_slots WHERE slot_name = '$slot1'");
psql_or_bail(1, "INSERT INTO gs_t SELECT g, repeat('y', 200) FROM generate_series(400001, 500000) g");
sleep(4);
is( scalar_query(1,
		"SELECT confirmed_flush_lsn FROM pg_replication_slots WHERE slot_name = '$slot1'"),
	$held,
	'n1: group slot does not move while the peer is down');

system_or_bail("$pg_bin/pg_ctl", '-D', $datadirs->[1], '-w', '-l',
	"$datadirs->[1]/restart.log", 'start');
is( poll_scalar(1, "SELECT blocked_reason IS NULL FROM spock.group_slot_status()", 't'),
	't',
	'n1: not blocked once the peer is back');
is( poll_scalar(2, "SELECT count(*) FROM gs_t WHERE id > 400000", '100000', 120),
	'100000', 'n2 received the rows written while it was down');
is( poll_scalar(1,
		"SELECT confirmed_flush_lsn > '$held'::pg_lsn FROM pg_replication_slots WHERE slot_name = '$slot1'",
		't'),
	't',
	'n1: group slot moves again');

# Turning the feature off stops the worker and leaves the slot.  The slot can
# only be dropped then, and only through spock.drop_group_slot().
my $refused = `$pg_bin/psql -X -p $ports->[0] -d $dbname -t -c "SELECT spock.drop_group_slot()" 2>&1`;
like($refused, qr/spock\.group_slots_enabled is on/,
	'drop_group_slot() refuses while the feature is on');

set_guc(1, 'spock.group_slots_enabled', 'off');
is( poll_scalar(1,
		"SELECT count(*) FROM pg_stat_activity WHERE backend_type LIKE 'spock group_slot%'",
		'0'),
	'0',
	'n1: worker stopped');
is( scalar_query(1, "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$slot1'"),
	'1', 'n1: slot is still there with the feature off');

is(scalar_query(1, "SELECT spock.drop_group_slot()"), 't', 'drop_group_slot() reports the slot gone');
is( scalar_query(1, "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$slot1'"),
	'0', 'n1: slot dropped');
is( scalar_query(1,
		"SELECT (SELECT count(*) FROM spock.group_slot_state) + "
	  . "(SELECT count(*) FROM spock.group_slot_membership) + "
	  . "(SELECT count(*) FROM spock.group_slot_member_progress)"),
	'0', 'n1: group slot state removed');

# On again: a new slot, as on the first start.
set_guc(1, 'spock.group_slots_enabled', 'on');
is( poll_scalar(1, "SELECT slot_present FROM spock.group_slot_status()", 't'),
	't',
	'n1: new group slot after the feature is turned on again');
is(scalar_query(1, "SELECT blocked_reason IS NULL AND NOT repair_required FROM spock.group_slot_status()"),
	't', 'n1: new slot needs no repair');

# A slot that falls further behind than max_slot_wal_keep_size is invalidated
# by the server.  With the safety mode off the worker does not move the slot,
# so it falls behind as this node writes WAL.
set_guc(1, 'spock.group_slots_safety_mode', 'off');
is( poll_scalar(1, "SELECT blocked_reason FROM spock.group_slot_status()", 'safety_mode_off', 90),
	'safety_mode_off', 'n1: worker does not move the slot with the safety mode off');
set_guc(1, 'max_slot_wal_keep_size', '1MB');
psql_or_bail(1, "INSERT INTO gs_t SELECT g, repeat('z', 200) FROM generate_series(600001, 700000) g");
is( poll_scalar(2, "SELECT count(*) FROM gs_t WHERE id > 600000", '100000', 120),
	'100000', 'n2 received the rows');
psql_or_bail(1, "SELECT pg_switch_wal()");
psql_or_bail(1, "CHECKPOINT");
is( poll_scalar(1,
		"SELECT wal_status FROM pg_replication_slots WHERE slot_name = '$slot1'", 'lost'),
	'lost', 'n1: the server invalidated the group slot');
is( poll_scalar(1, "SELECT blocked_reason FROM spock.group_slot_status()", 'slot_invalidated'),
	'slot_invalidated', 'n1: worker reports the invalidated slot');
is(scalar_query(1, "SELECT repair_required FROM spock.group_slot_status()"),
	't', 'n1: repair is required');

set_guc(1, 'max_slot_wal_keep_size', '-1');
set_guc(1, 'spock.group_slots_safety_mode', 'strict');
my $strict = `$pg_bin/psql -X -p $ports->[0] -d $dbname -t -c "SELECT spock.repair_group_slot('recreate')" 2>&1`;
like($strict, qr/strict safety mode/, 'repair refuses to recreate in strict mode');
set_guc(1, 'spock.group_slots_safety_mode', 'repair');
like(scalar_query(1, "SELECT spock.repair_group_slot('recreate')"),
	qr/recreated/, 'repair recreates the invalidated slot');
set_guc(1, 'spock.group_slots_safety_mode', 'strict');
is( poll_scalar(1,
		"SELECT wal_status <> 'lost' FROM pg_replication_slots WHERE slot_name = '$slot1'", 't'),
	't', 'n1: the new slot is usable');
is( poll_scalar(1, "SELECT blocked_reason IS NULL AND NOT repair_required FROM spock.group_slot_status()", 't', 90),
	't', 'n1: not blocked after the repair');

# The other node was not touched by any of this.
is(scalar_query(2, "SELECT slot_present FROM spock.group_slot_status()"),
	't', 'n2: group slot still present');

destroy_cluster('Destroy cluster');
done_testing();
