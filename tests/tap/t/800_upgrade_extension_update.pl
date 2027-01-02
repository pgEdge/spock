#!/usr/bin/env perl
#
# 800_upgrade_extension_update.pl - ALTER EXTENSION spock UPDATE: at the current version under a live subscription, and from the previous version
#
# tier: pr
#
# A spock upgrade ends with ALTER EXTENSION spock UPDATE on every node.
# Part one runs it on both nodes of a replicating pair that already hold
# the default version: it must succeed as a no-op, leave the version as it
# is, and keep the subscriptions replicating in both directions.
#
# Part two installs spock at the newest version below the default that
# the installed scripts can still create and update from, on a separate
# node, and asserts: that the library of the default version refuses DDL
# with a hint to update while the catalog lacks spock.reserved_object (it
# fails closed rather than letting a bare "relation does not exist" out),
# that the update succeeds and DDL runs again, and that the updated catalog
# (tables, columns, functions, views, sequences and SQL function bodies) is
# the same as that of a node installed fresh at the default version, so the
# chain of update scripts under sql/ produces the schema of the base script.
# That part is skipped where no older version is installable, which is the
# case for an install made from this repository alone: it carries no base
# script of an older version, and the library of the default version
# cannot create subscriptions on an older catalog, so the live-subscription
# case across versions is covered by 802_upgrade_rolling.pl with the old
# binaries instead.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(pg_bin create_cluster destroy_cluster psql psql_or_bail
                 psql_ok psql_fails scalar_query node_conninfo sub_create
                 wait_for_sub_status wait_for_row sync_nodes);

sub extversion { scalar_query($_[0], "SELECT extversion FROM pg_extension WHERE extname = 'spock'") }

# ---------------------------------------------------------------------------
# Which older version, if any, can be installed and updated to the default
# ---------------------------------------------------------------------------

my $sharedir = `"${\ pg_bin()}/pg_config" --sharedir`;
chomp $sharedir;
my $extdir = "$sharedir/extension";
my ($default) = (do { local (@ARGV, $/) = "$extdir/spock.control"; <> } // '')
    =~ /^default_version\s*=\s*'([^']+)'/m;
die "no default_version in $extdir/spock.control\n" unless $default;

# Scripts: spock--V.sql installs V; spock--A--B.sql updates A to B.  A
# version is installable when a chain of scripts from a base script reaches
# it.  Only plain dotted versions are considered.
my (%base, %next);
for my $path (glob("$extdir/spock--*.sql")) {
    my ($name) = $path =~ m{/spock--(.+)\.sql$};
    if ($name =~ /^(.+?)--(.+)$/) { push @{ $next{$1} }, $2 }
    else                          { $base{$name} = 1 }
}
sub reachable {
    my (@from) = @_;
    my %seen;
    while (my $v = shift @from) {
        next if $seen{$v}++;
        push @from, @{ $next{$v} // [] };
    }
    return \%seen;
}
sub version_key { join('.', map { sprintf('%06d', $_) } split /\./, $_[0]) }
my $installable = reachable(keys %base);
my ($previous) = sort { version_key($b) cmp version_key($a) }
    grep { /^\d+(\.\d+)*$/ && version_key($_) lt version_key($default) && reachable($_)->{$default} }
    keys %$installable;

# ---------------------------------------------------------------------------
note("ALTER EXTENSION spock UPDATE at $default under a live subscription");
# ---------------------------------------------------------------------------

create_cluster(3, "three nodes at spock $default");
psql_or_bail(1, "CREATE TABLE public.t_upgrade (id int PRIMARY KEY, v text); INSERT INTO public.t_upgrade VALUES (1, 'before')");
sub_create(2, 'sub_n2_n1', 1);
sub_create(1, 'sub_n1_n2', 2, sync_structure => 0, sync_data => 0);
ok(wait_for_row(2, 'public.t_upgrade', "id = 1"), 'the table and its row replicate from n1 to n2');
psql_or_bail(2, "INSERT INTO public.t_upgrade VALUES (2, 'from n2')");
ok(wait_for_row(1, 'public.t_upgrade', "id = 2"), 'a row replicates from n2 to n1');

for my $node (2, 1) {
    my ($rc, $out, $err) = psql($node, "ALTER EXTENSION spock UPDATE");
    is($rc, 0, "ALTER EXTENSION spock UPDATE succeeds on n$node") or diag($err);
    is(extversion($node), $default, "n$node stays at $default");
    ok(wait_for_sub_status(2, 'sub_n2_n1', 'replicating', 60), "n2 still replicates from n1 after the update of n$node");
    ok(wait_for_sub_status(1, 'sub_n1_n2', 'replicating', 60), "n1 still replicates from n2 after the update of n$node");
}
psql_or_bail(1, "INSERT INTO public.t_upgrade VALUES (3, 'after')");
ok(wait_for_row(2, 'public.t_upgrade', "id = 3"), 'a row replicates from n1 to n2 after both updates');
psql_or_bail(2, "INSERT INTO public.t_upgrade VALUES (4, 'after')");
ok(wait_for_row(1, 'public.t_upgrade', "id = 4"), 'a row replicates from n2 to n1 after both updates');
ok(sync_nodes(1, 2) && sync_nodes(2, 1), 'both nodes have applied everything');
is(scalar_query(2, "SELECT string_agg(id::text, ',' ORDER BY id) FROM public.t_upgrade"), '1,2,3,4',
   'n2 holds every row');

# ---------------------------------------------------------------------------
note('ALTER EXTENSION spock UPDATE from the previous installable version');
# ---------------------------------------------------------------------------

my %catalog = (
    tables => q{
        SELECT string_agg(table_name, E'\n' ORDER BY table_name)
        FROM information_schema.tables
        WHERE table_schema = 'spock' AND table_type = 'BASE TABLE'},
    columns => q{
        SELECT string_agg(table_name || '.' || column_name || ' ' || udt_name
            || CASE WHEN is_nullable = 'NO' THEN ' NOT NULL' ELSE '' END,
            E'\n' ORDER BY table_name, ordinal_position)
        FROM information_schema.columns WHERE table_schema = 'spock'},
    functions => q{
        SELECT string_agg(proname || '(' || pg_get_function_arguments(oid) || '):' || prokind::text,
            E'\n' ORDER BY proname, pg_get_function_arguments(oid))
        FROM pg_proc WHERE pronamespace = 'spock'::regnamespace},
    views => q{
        SELECT string_agg(viewname || ':' || regexp_replace(definition, '\s+', ' ', 'g'),
            E'\n' ORDER BY viewname)
        FROM pg_views WHERE schemaname = 'spock'},
    sequences => q{
        SELECT string_agg(sequence_name, E'\n' ORDER BY sequence_name)
        FROM information_schema.sequences WHERE sequence_schema = 'spock'},
    'sql function bodies' => q{
        SELECT string_agg(proname || '(' || pg_get_function_arguments(p.oid) || '):'
            || regexp_replace(pg_get_functiondef(p.oid), '\s+', ' ', 'g'),
            E'\n' ORDER BY proname, pg_get_function_arguments(p.oid))
        FROM pg_proc p JOIN pg_language l ON l.oid = p.prolang
        WHERE p.pronamespace = 'spock'::regnamespace AND l.lanname IN ('plpgsql', 'sql')},
);

SKIP: {
    skip "no spock version below $default in $extdir can be installed and updated to it", 5 + keys %catalog
        unless $previous;

    psql_or_bail(3, "DROP EXTENSION spock CASCADE");
    psql_or_bail(3, "CREATE EXTENSION spock VERSION '$previous'");
    psql_or_bail(3, "SELECT spock.node_create('n3', '" . node_conninfo(3) . "')");
    is(extversion(3), $previous, "n3 runs the spock $previous catalog with the $default library");

    # On a spock node the library consults spock.reserved_object for every
    # DDL statement.
    my $has_reserved_object = scalar_query(3,
        "SELECT count(*) FROM pg_tables WHERE schemaname = 'spock' AND tablename = 'reserved_object'") eq '1';
    if ($has_reserved_object) {
        psql_ok(3, "CREATE TABLE public.t_pending (id int PRIMARY KEY)",
                "DDL runs at $previous, whose catalog has spock.reserved_object");
        psql_or_bail(3, "DROP TABLE public.t_pending");
    } else {
        psql_fails(3, "CREATE TABLE public.t_pending (id int PRIMARY KEY)",
                   qr/catalog "spock\.reserved_object" does not exist.*ALTER EXTENSION spock UPDATE/s,
                   "DDL is refused with a hint to update while the $previous catalog lacks spock.reserved_object");
    }

    my ($rc, $out, $err) = psql(3, "ALTER EXTENSION spock UPDATE");
    is($rc, 0, "ALTER EXTENSION spock UPDATE from $previous succeeds on n3") or diag($err);
    is(extversion(3), $default, "n3 is at $default");
    psql_ok(3, "CREATE TABLE public.t_after (id int PRIMARY KEY)", 'DDL runs on n3 after the update');

    for my $what (sort keys %catalog) {
        my (undef, $updated) = psql(3, $catalog{$what});
        my (undef, $fresh)   = psql(1, $catalog{$what});
        is($updated, $fresh, "$what of the updated n3 match the fresh n1");
    }
}

destroy_cluster('teardown');
done_testing();
