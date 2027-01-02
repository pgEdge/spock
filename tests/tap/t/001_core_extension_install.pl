#!/usr/bin/env perl
#
# 001_core_extension_install.pl - the spock extension on a freshly created node
#
# tier: pr
#
# The first thing every other test relies on: CREATE EXTENSION spock on a
# node registers the node, seeds the default replication sets, and exposes
# the information functions and views a node answers without any
# replication running.  The test drives a two-node cluster and asserts the
# extension version, the node catalog, the seeded replication sets, the
# spock.settings view and its DSN redaction, spock.redact_dsn(),
# spock.get_system_info(), spock.wal_size_bytes() and
# spock.xact_commit_timestamp_origin(), the last one both for a local
# commit and for a commit that arrived through a subscription.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster node_datadir node_conninfo
                 psql psql_or_bail psql_ok psql_fails scalar_query query_rows
                 set_guc reset_guc sub_create sync_nodes);

create_cluster(2, 'two-node cluster');

# ---------------------------------------------------------------------------
# The extension and its node
# ---------------------------------------------------------------------------
note('extension and node catalog');

is(scalar_query(1, "SELECT extversion = spock.spock_version() FROM pg_extension WHERE extname = 'spock'"),
   't', 'installed extension version equals spock_version()');
like(scalar_query(1, "SELECT spock.spock_version_num()"), qr/^\d{5,}$/,
     'spock_version_num() is a numeric version');
is(scalar_query(1, "SELECT spock.spock_max_proto_version() >= spock.spock_min_proto_version()"),
   't', 'protocol version range is consistent');
is(scalar_query(1, "SELECT extension_update_pending FROM spock.node_status"),
   'f', 'node_status reports no pending extension update');

for my $n (1, 2) {
    is(scalar_query($n, "SELECT node_name FROM spock.node"), "n$n",
       "n$n knows only itself before any subscription");
    is(scalar_query($n, "SELECT n.node_name FROM spock.local_node ln JOIN spock.node n USING (node_id)"),
       "n$n", "n$n local_node points at its own node row");
    is(scalar_query($n, "SELECT node_name FROM spock.node_info()"), "n$n",
       "n$n node_info() names the local node");
}

is(scalar_query(1, "SELECT string_agg(set_name, ',' ORDER BY set_name) FROM spock.replication_set"),
   'ddl_sql,default,default_insert_only',
   'node_create() seeds the default, default_insert_only and ddl_sql replication sets');
is(scalar_query(1, "SELECT replicate_insert::text || replicate_update::text || replicate_delete::text || replicate_truncate::text " .
                   "FROM spock.replication_set_status WHERE set_name = 'default'"),
   'truetruetruetrue', 'default replicates every operation');
is(scalar_query(1, "SELECT replicate_insert::text || replicate_update::text || replicate_delete::text || replicate_truncate::text " .
                   "FROM spock.replication_set_status WHERE set_name = 'default_insert_only'"),
   'truefalsefalsetrue', 'default_insert_only replicates inserts and truncates only');

# ---------------------------------------------------------------------------
# spock.settings and DSN redaction
# ---------------------------------------------------------------------------
note('settings view and redact_dsn()');

is(scalar_query(1, "SELECT count(*) > 20 FROM spock.settings WHERE name LIKE 'spock.%'"),
   't', 'settings lists the spock parameters');
is(scalar_query(1, "SELECT string_agg(name || '=' || setting, ',' ORDER BY name) FROM spock.settings " .
                   "WHERE name IN ('wal_level', 'track_commit_timestamp')"),
   'track_commit_timestamp=on,wal_level=logical',
   'settings includes the core parameters replication depends on');
is(scalar_query(1, "SELECT setting FROM spock.settings WHERE name = 'spock.enable_ddl_replication'"),
   'on', 'settings shows the value the cluster was configured with');

set_guc(1, 'spock.extra_connection_options', 'password=topsecret connect_timeout=5');
is(scalar_query(1, "SELECT setting FROM spock.settings WHERE name = 'spock.extra_connection_options'"),
   'password=********connect_timeout=5',
   'settings redacts the password in spock.extra_connection_options');
is(scalar_query(1, "SELECT current_setting('spock.extra_connection_options') LIKE '%topsecret%'"),
   't', 'the raw parameter still holds the password');
reset_guc(1, 'spock.extra_connection_options');

my @redact = (
    ['host=h dbname=d password=secret user=u',   'host=h dbname=d password=******** user=u'],
    ["host=h password='se cret' user=u",         'host=h password=******** user=u'],
    ['host=h PASSWORD = secret',                  'host=h PASSWORD = ********'],
    ['postgresql://u:secret@h:5432/d',            'postgresql://u:********@h:5432/d'],
    ['host=h dbname=d user=u',                    'host=h dbname=d user=u'],
);
for my $case (@redact) {
    my ($in, $want) = @$case;
    (my $want_squeezed = $want) =~ s/\s+//g;
    is(scalar_query(1, "SELECT spock.redact_dsn(\$dsn\$$in\$dsn\$)"), $want_squeezed,
       "redact_dsn() hides the password in '$in'");
}
is(scalar_query(1, "SELECT spock.redact_dsn(NULL) IS NULL"), 't', 'redact_dsn(NULL) is NULL');

# ---------------------------------------------------------------------------
# get_system_info() and wal_size_bytes()
# ---------------------------------------------------------------------------
note('get_system_info() and wal_size_bytes()');

my $datadir = node_datadir(1);
is(scalar_query(1, "SELECT data_directory FROM spock.get_system_info()"), $datadir,
   'get_system_info() reports the data directory');
open(my $pidfh, '<', "$datadir/postmaster.pid") or die "cannot read postmaster.pid: $!";
chomp(my $postmaster_pid = <$pidfh>);
close($pidfh);
is(scalar_query(1, "SELECT postmaster_pid FROM spock.get_system_info()"), $postmaster_pid,
   'get_system_info() reports the postmaster pid');
is(scalar_query(1, "SELECT postmaster_start_time = pg_postmaster_start_time() FROM spock.get_system_info()"),
   't', 'get_system_info() reports the postmaster start time');
is(scalar_query(1, "SELECT postgres_version_num = current_setting('server_version_num')::int " .
                   "AND spock_version = spock.spock_version() " .
                   "AND spock_version_num = spock.spock_version_num() " .
                   "AND protocol_version = spock.spock_max_proto_version() " .
                   "AND min_protocol_version = spock.spock_min_proto_version() FROM spock.get_system_info()"),
   't', 'get_system_info() versions agree with the version functions');
is(scalar_query(1, "SELECT hostname IS NOT NULL AND os_name IS NOT NULL AND architecture IS NOT NULL " .
                   "AND cpu_count > 0 AND memory_bytes > 0 FROM spock.get_system_info()"),
   't', 'get_system_info() reports host, OS, CPU and memory');
is(scalar_query(1, "SELECT data_disk_free_bytes > 0 AND data_disk_free_bytes <= data_disk_total_bytes " .
                   "AND wal_disk_free_bytes > 0 AND wal_disk_free_bytes <= wal_disk_total_bytes " .
                   "FROM spock.get_system_info()"),
   't', 'get_system_info() reports sane disk figures');

# The sum of pg_ls_waldir() can move by a segment between the two reads, so
# the comparison allows one segment either way.
is(scalar_query(1, "SELECT abs(spock.wal_size_bytes() - (SELECT sum(size) FROM pg_ls_waldir())) " .
                   "<= pg_size_bytes(current_setting('wal_segment_size'))"),
   't', 'wal_size_bytes() equals the size of pg_wal');

# ---------------------------------------------------------------------------
# xact_commit_timestamp_origin(): local and replicated commits
# ---------------------------------------------------------------------------
note('xact_commit_timestamp_origin()');

psql_or_bail(1, "CREATE TABLE public.origin_probe (id int PRIMARY KEY, v text)");
psql_or_bail(2, "CREATE TABLE public.origin_probe (id int PRIMARY KEY, v text)");
psql_or_bail(1, "INSERT INTO public.origin_probe VALUES (1, 'local')");

is(scalar_query(1, "SELECT roident FROM public.origin_probe p, " .
                   "LATERAL spock.xact_commit_timestamp_origin(p.xmin) WHERE id = 1"),
   '0', 'a local commit has replication origin 0');
is(scalar_query(1, "SELECT o.timestamp = pg_xact_commit_timestamp(p.xmin) FROM public.origin_probe p, " .
                   "LATERAL spock.xact_commit_timestamp_origin(p.xmin) o WHERE id = 1"),
   't', 'the commit timestamp equals pg_xact_commit_timestamp()');
is(scalar_query(1, "SELECT o.timestamp IS NULL AND o.roident IS NULL " .
                   "FROM spock.xact_commit_timestamp_origin('4294967295'::xid) o"),
   't', 'an unknown transaction yields NULLs');
is(scalar_query(1, "SELECT spock.xact_commit_timestamp_origin(NULL) IS NULL"), 't',
   'a NULL xid yields NULL');

# The complex case: a commit applied from a peer carries that peer's origin.
sub_create(2, 'sub_n2_n1', 1, repsets => ['default'], sync_structure => 0, sync_data => 0);
psql_or_bail(1, "INSERT INTO public.origin_probe VALUES (2, 'from n1')");
ok(sync_nodes(1, 2), 'the row from n1 is applied on n2');

# The apply worker commits each transaction under the node id of the node
# that originated it, not under the subscription's own origin, so the
# roident is n1's node id as known on n2.
is(scalar_query(2, "SELECT roident = (SELECT node_id FROM spock.node WHERE node_name = 'n1') " .
                   "FROM public.origin_probe p, LATERAL spock.xact_commit_timestamp_origin(p.xmin) WHERE id = 2"),
   't', "the replicated row carries the originating node's id as its origin");
# The apply worker commits with the provider's commit timestamp, so the
# origin timestamp on n2 is the one n1 recorded, not the time of apply.
my $ts_on_n1 = scalar_query(1,
    "SELECT extract(epoch FROM pg_xact_commit_timestamp(xmin))::text FROM public.origin_probe WHERE id = 2");
my $ts_on_n2 = scalar_query(2,
    "SELECT extract(epoch FROM o.timestamp)::text FROM public.origin_probe p, " .
    "LATERAL spock.xact_commit_timestamp_origin(p.xmin) o WHERE id = 2");
is($ts_on_n2, $ts_on_n1, "the replicated row carries the provider's commit timestamp");

is(scalar_query(2, "SELECT node_name FROM spock.peer_status WHERE NOT is_local"), 'n1',
   'after subscribing, n2 lists n1 as a peer');

destroy_cluster('teardown');
done_testing();
