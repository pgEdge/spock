#!/usr/bin/env perl
#
# 102_node_info_propagation.pl - node metadata: node_alter, propagation, refresh
#
# tier: pr
#
# Every node caches a copy of each peer's spock.node row (location, country,
# info).  A change to a node's own row is broadcast to its direct subscribers
# by the node_info_broadcast trigger (node_info_emit on the provider,
# node_info_apply on the subscriber); node_alter() edits the own row with
# validation of the "tiebreaker" key; node_refresh_info() pulls a peer's row
# over a connection for peers that missed the broadcast; and
# sub_resync_table() warns when the cached provider row is stale.
#
# On a three-node full mesh the test asserts, in this order: node_alter()
# validation and merging on the local row; automatic propagation of raw
# UPDATEs and of node_alter() to the peers, including SQL NULL info and
# normalised tiebreakers; what the receiver refuses (an unparseable
# tiebreaker, an identity conflict) and what node_info_apply() does on its
# own; single-peer and bulk node_refresh_info(), with the resync warning
# around it; and the refresh failure modes: a peer reachable only through an
# alternate interface, an unreachable peer in a bulk call, and a node row
# without any interface.

use strict;
use warnings;
use lib 't';
use Test::More;
use FindBin;
use SpockTest qw(create_cluster cross_wire destroy_cluster node_conninfo
                 node_port psql psql_or_bail psql_fails scalar_query
                 poll_query_until wait_for_sub_status log_offset wait_for_log
                 sync_nodes);

# The fresh-install and the upgrade script must declare the same objects.
{
    my $sql_dir = "$FindBin::Bin/../../../sql";
    my %script;
    for my $name ('spock--6.0.0.sql', 'spock--5.1.0--6.0.0.sql') {
        open(my $fh, '<', "$sql_dir/$name") or die "cannot open $sql_dir/$name: $!";
        local $/;
        $script{$name} = <$fh>;
        close($fh);
    }
    for my $sig (
        'CREATE FUNCTION spock\.node_info_emit\(',
        'CREATE FUNCTION spock\.node_info_apply\(',
        'CREATE FUNCTION spock\.node_info_broadcast\(\) RETURNS trigger',
        'CREATE TRIGGER node_info_broadcast_trigger',
        'CREATE FUNCTION spock\.node_alter\(',
        'CREATE FUNCTION spock\.node_refresh_info_one\(node_id oid, node_name name, dsn text,\s*'
            . 'OUT location text, OUT country text, OUT info jsonb\)',
        'CREATE FUNCTION spock\.node_refresh_info\(p_node_name name DEFAULT NULL\)',
    ) {
        my ($fresh)   = $script{'spock--6.0.0.sql'} =~ /($sig)/s;
        my ($upgrade) = $script{'spock--5.1.0--6.0.0.sql'} =~ /($sig)/s;
        ok(defined $fresh && defined $upgrade && $fresh eq $upgrade,
           "fresh-install and upgrade scripts both declare $sig");
    }
}

create_cluster(3, 'three-node cluster');
cross_wire(3, undef, 'full mesh among n1, n2 and n3');

my $n1_id = scalar_query(1, "SELECT node_id FROM spock.node_info()");

# A peer's cached column on a node.
sub cached {
    my ($node_num, $peer, $col) = @_;
    return scalar_query($node_num,
        "SELECT $col FROM spock.node WHERE node_name = '$peer'");
}

# Update a node's own row without broadcasting it, so that its peers'
# cached copies go stale.  session_replication_role = replica keeps the
# broadcast trigger from firing.
sub update_own_node_quiet {
    my ($node_num, $set_clause) = @_;
    psql_or_bail($node_num,
        "BEGIN; SET LOCAL session_replication_role = replica; " .
        "UPDATE spock.node SET $set_clause " .
        "WHERE node_id = (SELECT node_id FROM spock.node_info()); COMMIT");
}

note('node_alter on the local row');

psql_or_bail(1, "SELECT spock.node_alter(p_info_patch => '{\"tiebreaker\": 777}'::jsonb)");
is(cached(1, 'n1', "info->>'tiebreaker'"), '777', 'node_alter sets a tiebreaker');
psql_or_bail(1, "SELECT spock.node_alter(p_info_patch => '{\"region\": \"us-east\"}'::jsonb)");
is(cached(1, 'n1', "info->>'tiebreaker'"), '777',
   'merging an unrelated info key preserves the tiebreaker');
is(cached(1, 'n1', "info->>'region'"), 'us-east', 'the new info key was merged in');
psql_or_bail(1, "SELECT spock.node_alter(p_location => 'loc-n1-v2')");
is(cached(1, 'n1', 'location'), 'loc-n1-v2', 'node_alter updates the location');
is(cached(1, 'n1', "info->>'tiebreaker'"), '777',
   'a call that omits info leaves info alone');

psql_fails(1, "SELECT spock.node_alter(p_info_patch => '{\"tiebreaker\": \"42\"}'::jsonb)",
           qr/must be a JSON number/, 'node_alter rejects a string tiebreaker');
psql_fails(1, "SELECT spock.node_alter(p_info_patch => '{\"tiebreaker\": null}'::jsonb)",
           qr/must be a JSON number/, 'node_alter rejects a null tiebreaker');
psql_fails(1, "SELECT spock.node_alter(p_info_patch => '{\"tiebreaker\": \"abc\"}'::jsonb)",
           qr/must be a JSON number/, 'node_alter rejects a non-numeric tiebreaker');
psql_fails(1, "SELECT spock.node_alter(p_info_patch => '{\"tiebreaker\": 99999999999}'::jsonb)",
           qr/must fit a 32-bit integer/, 'node_alter rejects a tiebreaker outside 32 bits');
psql_fails(1, "SELECT spock.node_alter(p_info_patch => '[1]'::jsonb)",
           qr/must be a JSON object/, 'node_alter rejects an info patch that is not an object');
is(cached(1, 'n1', "info->>'tiebreaker'"), '777',
   'the row is unchanged after the rejected calls');

psql_or_bail(1, "SELECT spock.node_alter(p_info_patch => '{\"tiebreaker\": 5.0}'::jsonb)");
is(cached(1, 'n1', "info->'tiebreaker'"), '5', 'tiebreaker 5.0 is stored as the integer 5');
psql_or_bail(1, "SELECT spock.node_alter(p_info_patch => '{\"tiebreaker\": 1e2}'::jsonb)");
is(cached(1, 'n1', "info->'tiebreaker'"), '100', 'tiebreaker 1e2 is stored as the integer 100');

note('propagation to direct subscribers');

ok(poll_query_until(2, "SELECT info->'tiebreaker' FROM spock.node WHERE node_name = 'n1'", '100'),
   'n2 received the normalised tiebreaker from node_alter');
ok(poll_query_until(3, "SELECT info->'tiebreaker' FROM spock.node WHERE node_name = 'n1'", '100'),
   'n3 received it too');
is(cached(2, 'n1', 'location'), 'loc-n1-v2', 'n2 picked up the location in the same message');

psql_or_bail(1,
    "UPDATE spock.node SET location = 'loc-n1-v3', country = 'US', " .
    "info = '{\"tiebreaker\": 555}'::jsonb WHERE node_id = $n1_id");
ok(poll_query_until(2, "SELECT info->>'tiebreaker' FROM spock.node WHERE node_name = 'n1'", '555'),
   'a raw UPDATE of the own row propagates without any manual refresh');
is(cached(2, 'n1', "location || '|' || country"), 'loc-n1-v3|US',
   'location and country came along');
is(scalar_query(2, "SELECT node_name FROM spock.node WHERE node_id = (SELECT node_id FROM spock.local_node)"),
   'n2', 'incoming metadata never touches the receiving node\'s own row');

psql_or_bail(1, "UPDATE spock.node SET info = NULL WHERE node_id = $n1_id");
ok(poll_query_until(2, "SELECT (info IS NULL)::text FROM spock.node WHERE node_id = $n1_id", 'true'),
   'a SQL NULL info arrives as SQL NULL, not as jsonb null');
psql_or_bail(1, "SELECT spock.node_alter(p_info_patch => '{\"tiebreaker\": 777}'::jsonb)");
ok(poll_query_until(2, "SELECT info->>'tiebreaker' FROM spock.node WHERE node_name = 'n1'", '777'),
   'n2 converges back to tiebreaker 777');

note('what the receiver refuses');

my $off = log_offset(2);
psql_or_bail(1, "SELECT spock.node_info_emit('n1', 'loc-bad', 'US', '{\"tiebreaker\": \"abc\"}'::jsonb)");
ok(wait_for_log(2, qr/ignoring node-info message for node "n1": invalid "tiebreaker" value "abc"/, $off, 60),
   'n2 logs that it ignored a message with an unparseable tiebreaker');
is(cached(2, 'n1', "info->>'tiebreaker' || '|' || location"), '777|loc-n1-v3',
   'nothing of the rejected message was applied');

psql_or_bail(2, "UPDATE spock.node SET node_name = 'impostor' WHERE node_id = $n1_id");
$off = log_offset(2);
psql_or_bail(1, "SELECT spock.node_alter(p_info_patch => '{\"tiebreaker\": 888}'::jsonb)");
ok(wait_for_log(2, qr/identity conflict applying node-info update for node $n1_id/, $off, 60),
   'n2 logs an identity conflict when the id is known under another name');
ok(wait_for_log(2, qr/Node $n1_id is known locally as "impostor"/, $off, 60),
   'the log names the local name of the conflicting id');
is(scalar_query(2, "SELECT node_name || '|' || (info->>'tiebreaker') FROM spock.node WHERE node_id = $n1_id"),
   'impostor|777', 'the conflicting row was left untouched');
psql_or_bail(2, "UPDATE spock.node SET node_name = 'n1' WHERE node_id = $n1_id");
ok(poll_query_until(3, "SELECT info->>'tiebreaker' FROM spock.node WHERE node_name = 'n1'", '888'),
   'n3, with no conflict, applied the same update');
psql_or_bail(1, "SELECT spock.node_alter(p_info_patch => '{\"tiebreaker\": 777}'::jsonb)");
ok(poll_query_until(2, "SELECT info->>'tiebreaker' FROM spock.node WHERE node_name = 'n1'", '777'),
   'n2 is back in sync once the name matches again');

psql_or_bail(2, "INSERT INTO spock.node (node_id, node_name) VALUES (888888, 'ghost')");
is(scalar_query(2, "SELECT spock.node_info_apply('ghost', 'loc', 'CA', '{\"tiebreaker\": 3}'::jsonb)"),
   't', 'node_info_apply reports true for an existing row');
is(cached(2, 'ghost', 'location'), 'loc', 'the existing row carries the applied snapshot');
is(scalar_query(2, "SELECT spock.node_info_apply('newcomer', 'loc', 'CA', NULL)"),
   'f', 'node_info_apply reports false for an unknown name');
is(scalar_query(2, "SELECT count(*) FROM spock.node WHERE node_name = 'newcomer'"),
   '0', 'node_info_apply never creates a row');
psql_or_bail(2, "DELETE FROM spock.node WHERE node_id = 888888");

note('node_refresh_info for one peer and for all');

psql_fails(1, "SELECT spock.node_refresh_info('n1')",
           qr/cannot refresh info for the local node "n1" from itself/,
           'refreshing the local node from itself is refused');
psql_fails(1, "SELECT spock.node_refresh_info('nope')", qr/node "nope" not found/,
           'refreshing an unknown node is refused');

update_own_node_quiet(2, "location = 'loc-n2-v1', country = 'AA', info = '{\"tiebreaker\": 101}'::jsonb");
isnt(cached(1, 'n2', 'location'), 'loc-n2-v1', 'n1\'s cached row for n2 is stale before the refresh');
is(scalar_query(1, "SELECT spock.node_refresh_info('n2')"), 't', 'single-peer refresh returns true');
is(cached(1, 'n2', "location || '|' || country || '|' || (info->>'tiebreaker')"),
   'loc-n2-v1|AA|101', 'the refresh updated location, country and info for n2');

update_own_node_quiet(3, "location = 'loc-n3-v1', country = 'BB', info = '{\"tiebreaker\": 202}'::jsonb");
update_own_node_quiet(2, "location = 'loc-n2-v2'");
is(scalar_query(1, "SELECT spock.node_refresh_info()"), 't',
   'bulk refresh returns true when every peer is reachable');
is(cached(1, 'n3', 'location'), 'loc-n3-v1', 'bulk refresh updated n3');
is(cached(1, 'n2', 'location'), 'loc-n2-v2', 'bulk refresh updated n2 in the same call');

note('sub_resync_table warns about a stale cached provider row');

psql_or_bail(2, "CREATE TABLE public.resync_tbl (id int PRIMARY KEY, val text)");
ok(sync_nodes(2, 1), 'resync_tbl reached n1 through DDL replication');

my $resync_sql = "SELECT spock.sub_resync_table('sub_n1_n2', 'public.resync_tbl', false); " .
                 "SELECT spock.table_wait_for_sync('sub_n1_n2', 'public.resync_tbl')";
my ($rc, $out, $err) = psql(1, $resync_sql);
is($rc, 0, 'resync with a current cached provider row succeeds');
unlike($err, qr/differs from the provider/, 'no warning while the cached row is current');

update_own_node_quiet(2, "location = 'loc-n2-resync'");
($rc, $out, $err) = psql(1, $resync_sql);
is($rc, 0, 'resync still succeeds with a stale cached row');
like($err, qr/cached metadata of node "n2" differs from the provider's/,
     'resync warns about the stale cached provider row');
like($err, qr/spock\.node_refresh_info\('n2'\)/, 'the warning points at node_refresh_info');

is(scalar_query(1, "SELECT spock.node_refresh_info('n2')"), 't', 'refreshing n2 succeeds');
($rc, $out, $err) = psql(1, $resync_sql);
is($rc, 0, 'resync after the refresh succeeds');
unlike($err, qr/differs from the provider/, 'no warning once the cached row is refreshed');

note('refresh through an alternate interface');

psql_or_bail(1, "SELECT spock.node_add_interface('n2', 'n2_alt', '" . node_conninfo(2) . "')");
psql_or_bail(1, "SELECT spock.sub_alter_interface('sub_n1_n2', 'n2_alt')");
ok(wait_for_sub_status(1, 'sub_n1_n2', 'replicating', 60),
   'sub_n1_n2 replicates again on the alternate interface');
psql_or_bail(1, "SELECT spock.node_drop_interface('n2', 'n2')");

update_own_node_quiet(2, "location = 'loc-n2-v3'");
is(scalar_query(1, "SELECT spock.node_refresh_info('n2')"), 't',
   'single-peer refresh succeeds with only the alternate interface left');
is(cached(1, 'n2', 'location'), 'loc-n2-v3', 'the refresh through the fallback interface got the value');

note('refresh with an unreachable peer');

psql_or_bail(1, "SELECT spock.node_add_interface('n3', 'n3_unreachable', " .
                "'host=127.0.0.1 port=" . (node_port(3) + 10) . " dbname=regression')");
psql_or_bail(1, "SELECT spock.sub_alter_interface('sub_n1_n3', 'n3_unreachable')");
psql_or_bail(1, "SELECT spock.node_drop_interface('n3', 'n3')");

update_own_node_quiet(2, "location = 'loc-n2-v4'");
($rc, $out, $err) = psql(1, "SELECT spock.node_refresh_info()");
is($rc, 0, 'bulk refresh with an unreachable peer still returns');
is($out, 'f', 'bulk refresh returns false when a peer cannot be reached');
like($err, qr/could not refresh info for node "n3"/, 'the bulk call warns about the peer that failed');
is(cached(1, 'n2', 'location'), 'loc-n2-v4', 'the reachable peer was still updated');
psql_fails(1, "SELECT spock.node_refresh_info('n3')", qr/could not connect|connection/i,
           'single-peer refresh of the unreachable peer raises the connection error');

note('a node row without any interface');

psql_or_bail(1, "INSERT INTO spock.node (node_id, node_name) VALUES (999999, 'n_no_iface')");
psql_fails(1, "SELECT spock.node_refresh_info('n_no_iface')", qr/has no usable interface/,
           'single-peer refresh of a node without interface names the missing interface');
($rc, $out, $err) = psql(1, "SELECT spock.node_refresh_info()");
is($out, 'f', 'bulk refresh returns false when a peer has no interface');
like($err, qr/could not refresh info for node "n_no_iface"/,
     'the bulk call warns about the peer without interface');
psql_or_bail(1, "DELETE FROM spock.node WHERE node_id = 999999");

destroy_cluster('teardown');
done_testing();
