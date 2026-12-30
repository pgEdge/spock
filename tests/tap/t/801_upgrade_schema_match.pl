#!/usr/bin/env perl
#
# 801_upgrade_schema_match.pl - a node upgraded from the previous spock has the schema of a fresh install
#
# tier: weekly
#
# Upgrading spock means installing the new binaries, restarting, and
# running ALTER EXTENSION spock UPDATE, which applies the chain of update
# scripts under sql/.  The catalog that leaves behind must be the same as
# the one spock--<version>.sql creates on a fresh install: every table,
# column, function, view, sequence, view definition and SQL function body.
#
# The old spock is built from UPGRADE_OLD_REF (default v5_STABLE) and the
# new one from HEAD, each into its own copy of the PostgreSQL install
# (SpockTest::spock_build_tree).  One node starts on the old tree, installs
# the old extension, is restarted on the new tree and updated; another
# node starts on the new tree and installs the extension fresh.  The test
# then compares the two spock schemas category by category.  Skips when
# the old ref cannot be built against this server.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster psql psql_or_bail scalar_query
                 stop_node start_node spock_build_tree);

my $OLD_REF = $ENV{UPGRADE_OLD_REF} // 'v5_STABLE';
die "UPGRADE_OLD_REF '$OLD_REF' does not look like a git ref\n"
    unless $OLD_REF =~ m{^[A-Za-z0-9][A-Za-z0-9._/-]*$};

my $old_bin = spock_build_tree($OLD_REF, 'old');
plan skip_all => "spock $OLD_REF cannot be built against this PostgreSQL (no "
    . "check_simple_rowfilter_expr export, see spock_build_tree)" unless $old_bin;
my $new_bin = spock_build_tree('HEAD', 'head');

sub tree_version {
    my ($bin) = @_;
    my $sharedir = `"$bin/pg_config" --sharedir`;
    chomp $sharedir;
    my $ctl = "$sharedir/extension/spock.control";
    open(my $fh, '<', $ctl) or die "cannot read $ctl: $!";
    my ($v) = map { /default_version\s*=\s*'([^']+)'/ ? $1 : () } <$fh>;
    close($fh);
    return $v;
}
my $old_version = tree_version($old_bin);
my $new_version = tree_version($new_bin);
sub extversion { scalar_query($_[0], "SELECT extversion FROM pg_extension WHERE extname = 'spock'") }

# ---------------------------------------------------------------------------
note("n1 installs spock $old_version, n2 installs spock $new_version fresh");
# ---------------------------------------------------------------------------

create_cluster(2, 'two instances, to be re-versioned');
for my $node (1, 2) {
    psql_or_bail($node, "DROP EXTENSION spock CASCADE");
    stop_node($node);
}
start_node(1, bin => $old_bin);
psql_or_bail(1, "CREATE EXTENSION spock");
is(extversion(1), $old_version, "n1 starts at spock $old_version");

start_node(2, bin => $new_bin);
psql_or_bail(2, "CREATE EXTENSION spock");
is(extversion(2), $new_version, "n2 installs spock $new_version fresh");

# ---------------------------------------------------------------------------
note("n1 restarts on the $new_version binaries and updates");
# ---------------------------------------------------------------------------

# shared_preload_libraries = 'spock' is a bare name, so it resolves against
# the libdir of whichever binary starts the node.
stop_node(1);
start_node(1, bin => $new_bin);
my ($rc, $out, $err) = psql(1, "ALTER EXTENSION spock UPDATE");
is($rc, 0, "ALTER EXTENSION spock UPDATE succeeds from $old_version") or diag($err);
is(extversion(1), $new_version, "n1 is at spock $new_version after the update");

# ---------------------------------------------------------------------------
note('the upgraded schema matches the fresh one');
# ---------------------------------------------------------------------------

my @catalog = (
    [ tables => q{
        SELECT string_agg(table_name, E'\n' ORDER BY table_name)
        FROM information_schema.tables
        WHERE table_schema = 'spock' AND table_type = 'BASE TABLE'} ],
    # udt_name catches text against text[] (_text)
    [ 'columns (names and types)' => q{
        SELECT string_agg(table_name || '.' || column_name || ' ' || udt_name
            || CASE WHEN is_nullable = 'NO' THEN ' NOT NULL' ELSE '' END,
            E'\n' ORDER BY table_name, ordinal_position)
        FROM information_schema.columns WHERE table_schema = 'spock'} ],
    [ 'functions and procedures' => q{
        SELECT string_agg(proname || '(' || pg_get_function_arguments(oid) || '):' || prokind::text,
            E'\n' ORDER BY proname, pg_get_function_arguments(oid))
        FROM pg_proc WHERE pronamespace = 'spock'::regnamespace} ],
    [ views => q{
        SELECT string_agg(viewname, E'\n' ORDER BY viewname)
        FROM pg_views WHERE schemaname = 'spock'} ],
    [ sequences => q{
        SELECT string_agg(sequence_name, E'\n' ORDER BY sequence_name)
        FROM information_schema.sequences WHERE sequence_schema = 'spock'} ],
    [ 'view definitions' => q{
        SELECT string_agg(viewname || ':' || regexp_replace(definition, '\s+', ' ', 'g'),
            E'\n' ORDER BY viewname)
        FROM pg_views WHERE schemaname = 'spock'} ],
    # plpgsql and SQL bodies; C functions share the symbol name
    [ 'plpgsql and sql function bodies' => q{
        SELECT string_agg(proname || '(' || pg_get_function_arguments(p.oid) || '):'
            || regexp_replace(pg_get_functiondef(p.oid), '\s+', ' ', 'g'),
            E'\n' ORDER BY proname, pg_get_function_arguments(p.oid))
        FROM pg_proc p JOIN pg_language l ON l.oid = p.prolang
        WHERE p.pronamespace = 'spock'::regnamespace AND l.lanname IN ('plpgsql', 'sql')} ],
);
for my $category (@catalog) {
    my ($what, $sql) = @$category;
    my (undef, $upgraded) = psql(1, $sql);
    my (undef, $fresh)    = psql(2, $sql);
    is($upgraded, $fresh, "$what of the upgraded n1 match the fresh n2")
        or diag("upgraded:\n$upgraded\nfresh:\n$fresh");
}

destroy_cluster('teardown');
done_testing();
