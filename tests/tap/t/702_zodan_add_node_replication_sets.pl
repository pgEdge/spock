#!/usr/bin/env perl
#
# 702_zodan_add_node_replication_sets.pl - add_node gives the new node the source's replication sets
#
# tier: pr
#
# spock.add_node() must leave the new node with the source node's
# replication sets: the set definitions, which tables and sequences are in
# which set, and each table's row filter (Phase 8, sync_repsets_from_source).
# The structure sync alone puts every restored table in a built-in set, so
# without the mirroring a table only in a user-created set was neither
# copied nor replicated to the new node, a table in no set on the source
# was replicated out of the new node, and row filters were lost.
#
# add_node also refuses, before it changes anything, a new node that
# already has a schema in which the source replicates tables or sequences
# the new node lacks: the structure sync skips such a schema, and the
# source's changes to those relations would then fail to apply.
#
# The test sets up four tables on the source in four different set
# memberships, drives the refusal, then the join, and asserts the sets on
# the new node, what the initial copy contained, and what replicates in
# each direction afterwards.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster cross_wire destroy_cluster psql_or_bail
                 scalar_query node_conninfo set_guc log_offset log_since
                 zodan_load zodan_add_node wait_for_row wait_for_table_count
                 poll_query_until);

create_cluster(3, 'three instances: n1 and n2 a cluster, n3 blank');
cross_wire(2, ['n1', 'n2'], 'n1 and n2 replicate to each other');
zodan_load(3, blank => 1);

# The table memberships of a node, one entry per set and table, with the
# row filter.
sub memberships {
    my ($node) = @_;
    return scalar_query($node,
        "SELECT string_agg(rs.set_name || ':' || c.relname || ':' || "
        . "coalesce(pg_get_expr(rst.set_row_filter, rst.set_reloid), ''), ',' "
        . "ORDER BY rs.set_name, c.relname) "
        . "FROM spock.replication_set_table rst "
        . "JOIN spock.replication_set rs ON rs.set_id = rst.set_id "
        . "JOIN spock.local_node ln ON rs.set_nodeid = ln.node_id "
        . "JOIN pg_class c ON c.oid = rst.set_reloid "
        . "WHERE c.relname LIKE 'mr\\_%'");
}

# ---------------------------------------------------------------------------
note('four memberships on the source');
# ---------------------------------------------------------------------------

# The tables are created through AutoDDL, which puts each in default on n1
# and n2.  On n1, the source, they are then moved:
#   mr_default   stays in default
#   mr_custom    only in the user-created set mr_set
#   mr_excluded  in no set
#   mr_filtered  in default with a row filter
psql_or_bail(1, "CREATE TABLE public.$_ (id int PRIMARY KEY, v text)")
    for qw(mr_default mr_custom mr_excluded mr_filtered);
ok(poll_query_until(2, "SELECT count(*) FROM pg_class WHERE relname LIKE 'mr\\_%' AND relkind = 'r'", '4'),
   'the four tables reached n2 through ddl replication');

psql_or_bail(1, q{
    SELECT spock.repset_create('mr_set');
    SELECT spock.repset_remove_table('default', 'public.mr_custom');
    SELECT spock.repset_add_table('mr_set', 'public.mr_custom');
    SELECT spock.repset_remove_table('default', 'public.mr_excluded');
    SELECT spock.repset_remove_table('default', 'public.mr_filtered');
    SELECT spock.repset_add_table('default', 'public.mr_filtered', row_filter := 'id < 100');
});
psql_or_bail(1, "INSERT INTO public.$_ VALUES (1, 'before'), (200, 'before')")
    for qw(mr_default mr_custom mr_excluded mr_filtered);

my $n1_sets = memberships(1);
is($n1_sets, 'default:mr_default:,default:mr_filtered:(id<100),mr_set:mr_custom:',
   'n1 has the four memberships as set up');

# mr_skip holds a table and a sequence that n1 replicates.  The names do not
# start with mr_, so memberships() leaves them out.
psql_or_bail(1, q{
    CREATE SCHEMA mr_skip;
    CREATE TABLE mr_skip.skip_t (id int PRIMARY KEY, v text);
    CREATE SEQUENCE mr_skip.skip_seq;
    SELECT spock.repset_add_seq('default', 'mr_skip.skip_seq');
});

# ---------------------------------------------------------------------------
note('a schema the new node already has is refused');
# ---------------------------------------------------------------------------

psql_or_bail(3, "CREATE SCHEMA mr_skip");
my ($rc, $out, $err) = zodan_add_node(3, 1);
isnt($rc, 0, 'add_node refuses n3 while it has the schema mr_skip');
like($err, qr/schemas that already exist on new node n3: mr_skip\.skip_seq, mr_skip\.skip_t\./,
     'the error names the table and the sequence in mr_skip');
unlike($err, qr/Phase 2:/, 'add_node stopped before Phase 2');
is(scalar_query(3, "SELECT count(*) FROM spock.node"), '0', 'n3 has no spock node');
is(scalar_query(1, "SELECT count(*) FROM pg_replication_slots WHERE slot_name LIKE '%n3%'"), '0',
   'n1 has no slot for n3');
psql_or_bail(3, "DROP SCHEMA mr_skip");

# ---------------------------------------------------------------------------
note('the join');
# ---------------------------------------------------------------------------

# In Phase 10, n1 and n2 each subscribe to n3, which pauses n3's apply
# workers while the slot is created on n3.  If the slots had to wait for
# add_node's own transaction, a short pause timeout on n3 would run out.  An
# apply worker that then commits makes the subscription fail, but only if a
# change arrives in that window, so the test looks for the timeout itself.
set_guc(3, 'spock.pause_timeout', 4);
my $n3_log = log_offset(3);

($rc, $out, $err) = zodan_add_node(3, 1);
is($rc, 0, 'add_node n3 from n1 succeeds') or diag($err);
unlike(log_since(3, $n3_log), qr/apply worker pause timed out/,
       'no apply worker pause on n3 ran out during the join');
like($err, qr/Replication sets on n3 match n1/, 'add_node reports that the sets match');
is(scalar_query(3, "SELECT string_agg(rs.set_name || ':' || c.relname, ',' ORDER BY c.relname) "
                 . "FROM (SELECT set_id, set_reloid AS oid FROM spock.replication_set_table "
                 . "      UNION ALL SELECT set_id, set_seqoid FROM spock.replication_set_seq) m "
                 . "JOIN spock.replication_set rs ON rs.set_id = m.set_id "
                 . "JOIN spock.local_node ln ON rs.set_nodeid = ln.node_id "
                 . "JOIN pg_class c ON c.oid = m.oid "
                 . "JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'mr_skip'"),
   'default:skip_seq,default:skip_t',
   'once mr_skip was gone, the join created and copied its table and sequence');

# ---------------------------------------------------------------------------
note('the sets on the new node');
# ---------------------------------------------------------------------------

is(memberships(3), $n1_sets, 'n3 has the same memberships and row filter as n1');
is(scalar_query(3, "SELECT count(*) FROM spock.repset_diff('" . node_conninfo(1) . "', '" . node_conninfo(3) . "')"),
   '0', 'repset_diff finds no difference between n1 and n3');

# ---------------------------------------------------------------------------
note('the initial copy follows the sets');
# ---------------------------------------------------------------------------

is(scalar_query(3, "SELECT count(*) FROM public.mr_custom"), '2', 'mr_custom, only in mr_set, was copied to n3');
is(scalar_query(3, "SELECT count(*) FROM public.mr_excluded"), '0', 'mr_excluded, in no set, was not copied to n3');

# ---------------------------------------------------------------------------
note('replication after the join follows the sets');
# ---------------------------------------------------------------------------

psql_or_bail(1, "INSERT INTO public.mr_custom VALUES (2, 'after')");
ok(wait_for_row(3, 'public.mr_custom', 'id = 2'), 'a mr_custom row from n1 reaches n3');

psql_or_bail(3, q{
    INSERT INTO public.mr_excluded VALUES (3, 'from n3');
    INSERT INTO public.mr_filtered VALUES (3, 'from n3'), (300, 'from n3');
    INSERT INTO public.mr_custom VALUES (3, 'from n3');
});
# n3 sends its changes in commit order, so once this last row has arrived
# on n1 the earlier ones have too, or were never sent.
ok(wait_for_row(1, 'public.mr_custom', 'id = 3'), 'a mr_custom row from n3 reaches n1');
ok(wait_for_row(1, 'public.mr_filtered', 'id = 3'), 'a mr_filtered row inside the filter reaches n1');
is(scalar_query(1, "SELECT count(*) FROM public.mr_filtered WHERE id = 300"), '0',
   'a mr_filtered row outside the filter does not reach n1');
is(scalar_query(1, "SELECT count(*) FROM public.mr_excluded WHERE id = 3"), '0',
   'a mr_excluded row does not leave n3');

destroy_cluster('teardown');
done_testing();
