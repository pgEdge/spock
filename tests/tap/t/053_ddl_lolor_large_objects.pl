#!/usr/bin/env perl
#
# 053_ddl_lolor_large_objects.pl - large objects stored by lolor replicate
#
# tier: weekly
#
# lolor stores large objects in ordinary tables in the "lolor" schema.
# Those tables must be allowed into a replication set, otherwise a DROP
# EXTENSION migrates the objects only on the node where it ran and the
# other nodes are left with unreachable data.  The schema is reserved so
# that the structure sync excludes it, but, unlike the spock schema, not
# blocked from replication sets.
#
# The test needs lolor; ensure_lolor() builds it from its repository when
# it is not installed, which is why the file is in the weekly tier.  It
# drives a two-node cluster with lolor on both nodes and asserts that a
# subscription with structure sync succeeds with lolor present, that the
# lolor tables can join a replication set while the spock tables still
# cannot, and that a large object written on n1 arrives on n2.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster psql_ok psql_fails psql_or_bail
                 scalar_query sub_create poll_query_until ensure_lolor);

plan skip_all => 'lolor extension unavailable (clone or build failed)' unless ensure_lolor();

create_cluster(2, 'two-node cluster with lolor preloaded');

note('lolor on both nodes');
psql_ok(1, "CREATE EXTENSION lolor", 'lolor is installed on n1');
psql_ok(2, "CREATE EXTENSION lolor", 'lolor is installed on n2');
is(scalar_query(1, "SELECT exclude_from_dump::text || '/' || block_in_repset::text FROM spock.reserved_object " .
                   "WHERE name = 'lolor' AND kind = 'schema'"),
   'true/false', 'the lolor schema is excluded from the dump but not blocked from replication sets');

note('structure sync with lolor present');
# The dump excludes the lolor schema, so the sync does not try to recreate
# what n2 already has.
sub_create(2, 'sub_n2_n1', 1, repsets => ['default'], sync_structure => 1, sync_data => 1, timeout => 120);
is(scalar_query(2, "SELECT status FROM spock.sub_show_status('sub_n2_n1')"), 'replicating',
   'the subscription replicates after a structure sync with lolor on both ends');

note('lolor tables in a replication set');
psql_ok(1, "SELECT spock.repset_add_table('default', 'lolor.pg_largeobject')", 'lolor.pg_largeobject joins the default set');
psql_ok(1, "SELECT spock.repset_add_table('default', 'lolor.pg_largeobject_metadata')",
        'lolor.pg_largeobject_metadata joins the default set');
psql_fails(1, "SELECT spock.repset_add_table('default', 'spock.node')", qr/ignored schema spock/,
           'a spock table is still refused');

note('a large object replicates');
psql_ok(1, "SET lolor.node = 1; SELECT lo_from_bytea(0, '\\xdeadbeefcafe')", 'a large object is created on n1');
ok(poll_query_until(2, "SELECT encode(data, 'hex') FROM lolor.pg_largeobject", 'deadbeefcafe', 60),
   'the large object data arrived on n2');
is(scalar_query(2, "SELECT count(*) FROM lolor.pg_largeobject_metadata"), '1', 'its metadata arrived too');

destroy_cluster('teardown');
done_testing();
