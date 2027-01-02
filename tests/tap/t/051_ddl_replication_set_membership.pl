#!/usr/bin/env perl
#
# 051_ddl_replication_set_membership.pl - replication set placement by AutoDDL
#
# tier: pr
#
# With spock.enable_ddl_replication and spock.include_ddl_repset on,
# AutoDDL places every new table in a replication set: default when the
# table has a primary key, default_insert_only otherwise, since a set that
# replicates updates and deletes needs a replica identity.  Later ALTER
# TABLE statements re-evaluate the placement only when they add or drop
# the primary key, and a table an operator moved into a custom set stays
# there unless the drop of its key would break that set.
#
# A single node is enough: placement happens in the utility hook on the
# node issuing the DDL.  The test asserts, in that order, where CREATE
# TABLE puts a table with and without a key, that unrelated ALTERs leave
# the membership alone, how adding or dropping the key moves a table
# between the default sets, the warning and the fallback when a key is
# dropped from a custom set that replicates updates, mixed memberships,
# the inline primary key form of ADD COLUMN, and a table with REPLICA
# IDENTITY FULL, whose unrelated constraint drop must not evict it.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster psql psql_or_bail scalar_query);

create_cluster(1, 'single node');

# Comma-joined sorted list of the replication sets a table belongs to.
sub repsets_of {
    my ($relname) = @_;
    return scalar_query(1,
        "SELECT coalesce(string_agg(set_name, ',' ORDER BY set_name), '')" .
        " FROM spock.tables WHERE relname = '$relname' AND set_name IS NOT NULL");
}

psql_or_bail(1, "SELECT spock.repset_create('custom_full')");
psql_or_bail(1, "SELECT spock.repset_create('custom_insonly', replicate_update := false, replicate_delete := false)");

note('CREATE TABLE');
psql_or_bail(1, "CREATE TABLE public.with_key (id int PRIMARY KEY, a text)");
is(repsets_of('with_key'), 'default', 'a table with a primary key is placed in default');
psql_or_bail(1, "CREATE TABLE public.without_key (id int)");
is(repsets_of('without_key'), 'default_insert_only', 'a table without a key is placed in default_insert_only');

note('unrelated ALTER TABLE keeps the membership');
psql_or_bail(1, "ALTER TABLE with_key ADD COLUMN b int");
is(repsets_of('with_key'), 'default', 'ADD COLUMN does not change the default membership');
psql_or_bail(1, "ALTER TABLE without_key ADD COLUMN b int");
is(repsets_of('without_key'), 'default_insert_only', 'ADD COLUMN does not change the default_insert_only membership');

psql_or_bail(1, "CREATE TABLE public.custom_t (id int PRIMARY KEY, a text)");
psql_or_bail(1, "SELECT spock.repset_remove_table('default', 'custom_t')");
psql_or_bail(1, "SELECT spock.repset_add_table('custom_full', 'custom_t')");
is(repsets_of('custom_t'), 'custom_full', 'a table moved to a custom set starts there only');
psql_or_bail(1, "ALTER TABLE custom_t ADD COLUMN b int");
is(repsets_of('custom_t'), 'custom_full', 'ADD COLUMN leaves the custom membership alone');

note('the primary key moves a table between the default sets');
psql_or_bail(1, "CREATE TABLE public.drop_key (id int PRIMARY KEY, a text)");
psql_or_bail(1, "ALTER TABLE drop_key DROP CONSTRAINT drop_key_pkey");
is(repsets_of('drop_key'), 'default_insert_only', 'dropping the key moves the table from default to default_insert_only');

psql_or_bail(1, "CREATE TABLE public.add_key (b int)");
is(repsets_of('add_key'), 'default_insert_only', 'a table without a key starts in default_insert_only');
psql_or_bail(1, "ALTER TABLE add_key ADD COLUMN id int PRIMARY KEY");
is(repsets_of('add_key'), 'default', 'ADD COLUMN ... PRIMARY KEY, the inline form, promotes the table to default');

note('dropping the key from a custom set that replicates updates');
psql_or_bail(1, "CREATE TABLE public.custom_drop (id int PRIMARY KEY, a text)");
psql_or_bail(1, "SELECT spock.repset_remove_table('default', 'custom_drop')");
psql_or_bail(1, "SELECT spock.repset_add_table('custom_full', 'custom_drop')");
my ($rc, $out, $err) = psql(1, "ALTER TABLE custom_drop DROP CONSTRAINT custom_drop_pkey");
is($rc, 0, 'the key can be dropped');
like($err, qr/WARNING:.*no replica identity.*moving to/i, 'a warning says the table is moved');
is(repsets_of('custom_drop'), 'default_insert_only', 'the table falls back to default_insert_only');

note('a custom insert-only set keeps the table either way');
psql_or_bail(1, "CREATE TABLE public.insonly_drop (id int PRIMARY KEY, a text)");
psql_or_bail(1, "SELECT spock.repset_remove_table('default', 'insonly_drop')");
psql_or_bail(1, "SELECT spock.repset_add_table('custom_insonly', 'insonly_drop')");
psql_or_bail(1, "ALTER TABLE insonly_drop DROP CONSTRAINT insonly_drop_pkey");
is(repsets_of('insonly_drop'), 'custom_insonly', 'dropping the key leaves the table in the custom insert-only set');

psql_or_bail(1, "CREATE TABLE public.insonly_add (id int, a text)");
psql_or_bail(1, "SELECT spock.repset_remove_table('default_insert_only', 'insonly_add')");
psql_or_bail(1, "SELECT spock.repset_add_table('custom_insonly', 'insonly_add')");
($rc, $out, $err) = psql(1, "ALTER TABLE insonly_add ADD PRIMARY KEY (id)");
is($rc, 0, 'a key can be added to a table in a custom insert-only set');
like($err, qr/NOTICE:.*gained a primary key.*leaving membership unchanged/i, 'a notice says the membership is kept');
is(repsets_of('insonly_add'), 'custom_insonly', 'adding the key leaves the table in the custom set');

note('mixed memberships');
psql_or_bail(1, "CREATE TABLE public.mixed_full (id int PRIMARY KEY, a text)");
psql_or_bail(1, "SELECT spock.repset_add_table('custom_insonly', 'mixed_full')");
is(repsets_of('mixed_full'), 'custom_insonly,default', 'the table is in default and the custom insert-only set');
($rc, $out, $err) = psql(1, "ALTER TABLE mixed_full DROP CONSTRAINT mixed_full_pkey");
like($err, qr/WARNING:.*no replica identity.*moving to/i, 'a warning says the default membership is changed');
is(repsets_of('mixed_full'), 'custom_insonly,default_insert_only',
   'the table is evicted from default and kept in the custom insert-only set');

psql_or_bail(1, "CREATE TABLE public.mixed_insonly (id int)");
psql_or_bail(1, "SELECT spock.repset_add_table('custom_insonly', 'mixed_insonly')");
psql_or_bail(1, "ALTER TABLE mixed_insonly ADD PRIMARY KEY (id)");
is(repsets_of('mixed_insonly'), 'custom_insonly,default_insert_only',
   'adding a key to a table in two insert-only sets leaves both memberships');
psql_or_bail(1, "ALTER TABLE mixed_insonly DROP CONSTRAINT mixed_insonly_pkey");
is(repsets_of('mixed_insonly'), 'custom_insonly,default_insert_only',
   'dropping it again leaves both memberships as well');

note('REPLICA IDENTITY FULL without a key');
# A FULL identity replicates updates and deletes without a key.  Dropping
# an unrelated constraint must neither warn nor evict the table; before the
# fix the hook took the missing key for a dropped one.
psql_or_bail(1, "CREATE TABLE public.ri_full (id int PRIMARY KEY, a text, CONSTRAINT ri_full_a UNIQUE (a))");
psql_or_bail(1, "SELECT spock.repset_remove_table('default', 'ri_full')");
psql_or_bail(1, "SELECT spock.repset_add_table('custom_full', 'ri_full')");
psql_or_bail(1, "ALTER TABLE ri_full REPLICA IDENTITY FULL");
psql_or_bail(1, "ALTER TABLE ri_full DROP CONSTRAINT ri_full_pkey");
is(repsets_of('ri_full'), 'custom_full', 'dropping the key of a FULL identity table keeps it in the custom set');
($rc, $out, $err) = psql(1, "ALTER TABLE ri_full DROP CONSTRAINT ri_full_a");
is($rc, 0, 'an unrelated constraint can be dropped');
unlike($err, qr/WARNING/i, 'without a warning');
is(repsets_of('ri_full'), 'custom_full', 'and the custom membership is unchanged');

destroy_cluster('teardown');
done_testing();
