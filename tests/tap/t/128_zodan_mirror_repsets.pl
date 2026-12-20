use strict;
use warnings;
use Test::More;
use lib '.';
use lib 't';
use SpockTest qw(create_cluster destroy_cluster system_or_bail system_maybe
                 get_test_config cross_wire scalar_query
                 log_offset log_since);

# Z0DAN add_node must give the new node the source node's replication sets:
# the set definitions, which tables are in which set, and each table's row
# filter.  The structure sync alone puts every restored table in a built-in
# set, so before add_node copied the sets:
#   - a table only in a user-created set was neither copied nor replicated
#     to the new node,
#   - a table in no set on the source was replicated out of the new node,
#   - row filters were lost.
# add_node also refuses, before it changes anything, a new node that already
# has a schema in which the source replicates tables or sequences the new
# node lacks: Z0DAN would skip that schema, and the source's changes to them
# would fail to apply on the new node.

my $cfg  = get_test_config();
my $PG   = $cfg->{pg_bin};
my $DB   = $cfg->{db_name};
my $USER = $cfg->{db_user};
my $PASS = $cfg->{db_password};
my $HOST = $cfg->{host};

sub psql_ok {
    my ($node, $sql) = @_;
    my $port = $cfg->{node_ports}[$node - 1];
    return system_maybe("$PG/psql", '-X', '-p', $port, '-d', $DB,
                        '-v', 'ON_ERROR_STOP=1', '-c', $sql);
}

# Run SQL without a shell; returns (exit code, combined output).
sub psql_capture {
    my ($node, $sql) = @_;
    my $port = $cfg->{node_ports}[$node - 1];
    my $pid = open(my $fh, '-|');
    die "fork failed: $!" unless defined $pid;
    if ($pid == 0) {
        open(STDERR, '>&', \*STDOUT) or die "cannot dup STDERR: $!";
        exec("$PG/psql", '-X', '-p', $port, '-d', $DB,
             '-v', 'ON_ERROR_STOP=1', '-c', $sql);
        exit 127;
    }
    my $out = do { local $/; <$fh> } // '';
    close($fh);
    return ($? >> 8, $out);
}

sub wait_for_scalar {
    my ($node, $sql, $expected, $timeout) = @_;
    $timeout //= 60;
    for (1 .. $timeout) {
        my $v = scalar_query($node, $sql);
        return 1 if defined $v && $v eq $expected;
        sleep(1);
    }
    return 0;
}

sub dsn {
    my ($node) = @_;
    my $port = $cfg->{node_ports}[$node - 1];
    return "host=$HOST dbname=$DB port=$port user=$USER password=$PASS";
}

# The table memberships of a node, one line per set and table, with the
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

# --- Cluster: n1 and n2 cross-wired, n3 a blank node for add_node ------------

create_cluster(3, 'Create 3 instances for the replication set mirroring test');
cross_wire(2, ['n1', 'n2'], 'Cross-wire nodes n1 and n2');

ok(psql_ok(3, "SELECT spock.node_drop('n3')"), 'n3 spock node registration dropped');
ok(psql_ok(3, "CREATE EXTENSION IF NOT EXISTS dblink"), 'dblink installed on n3');

# The tables are created through AutoDDL, which puts each in default on n1
# and n2.  On n1, the source, they are then moved:
#   mr_default   stays in default
#   mr_custom    only in the user-created set mr_set
#   mr_excluded  in no set
#   mr_filtered  in default with a row filter
for my $t (qw(mr_default mr_custom mr_excluded mr_filtered)) {
    ok(psql_ok(1, "CREATE TABLE public.$t (id int PRIMARY KEY, v text)"),
       "$t created on n1");
}
ok(wait_for_scalar(2, "SELECT count(*) FROM pg_class WHERE relname LIKE 'mr\\_%' AND relkind = 'r'", '4'),
   'the tables reached n2');

ok(psql_ok(1, "SELECT spock.repset_create('mr_set')"), 'mr_set created on n1');
ok(psql_ok(1, "SELECT spock.repset_remove_table('default', 'public.mr_custom')"
             . "; SELECT spock.repset_add_table('mr_set', 'public.mr_custom')"),
   'mr_custom moved to mr_set on n1');
ok(psql_ok(1, "SELECT spock.repset_remove_table('default', 'public.mr_excluded')"),
   'mr_excluded taken out of default on n1');
ok(psql_ok(1, "SELECT spock.repset_remove_table('default', 'public.mr_filtered')"
             . "; SELECT spock.repset_add_table('default', 'public.mr_filtered', "
             . "row_filter := 'id < 100')"),
   'mr_filtered in default with a row filter on n1');

for my $t (qw(mr_default mr_custom mr_excluded mr_filtered)) {
    ok(psql_ok(1, "INSERT INTO public.$t VALUES (1, 'before'), (200, 'before')"),
       "rows in $t on n1 before the join");
}

my $n1_sets = memberships(1);
is($n1_sets,
   'default:mr_default:,default:mr_filtered:(id<100),mr_set:mr_custom:',
   'n1 memberships as set up');

# mr_skip holds a table and a sequence that n1 replicates.  The names do not
# start with mr_, so memberships() leaves them out.
ok(psql_ok(1, "CREATE SCHEMA mr_skip; "
             . "CREATE TABLE mr_skip.skip_t (id int PRIMARY KEY, v text); "
             . "CREATE SEQUENCE mr_skip.skip_seq"),
   'schema mr_skip with a table and a sequence created on n1');
ok(psql_ok(1, "SELECT spock.repset_add_seq('default', 'mr_skip.skip_seq')"),
   'mr_skip.skip_seq added to default on n1');

# --- A schema the new node already has ----------------------------------------

system_or_bail("$PG/psql", '-X', '-p', $cfg->{node_ports}[2], '-d', $DB,
               '-v', 'ON_ERROR_STOP=1', '-f', '../../samples/Z0DAN/zodan.sql');
pass('Z0DAN procedures loaded on n3');

ok(psql_ok(3, "CREATE SCHEMA mr_skip"), 'n3 already has an empty schema mr_skip');
my ($rc, $out) = psql_capture(3,
    "CALL spock.add_node('n1', '" . dsn(1) . "', 'n3', '" . dsn(3) . "', "
    . "true, 'CA', 'USA', '{}'::jsonb)");
isnt($rc, 0, 'add_node refuses n3 while it has schema mr_skip');
like($out, qr/schemas that already exist on new node n3: mr_skip\.skip_seq, mr_skip\.skip_t\./,
     'the error names the table and the sequence in mr_skip');
unlike($out, qr/Phase 2:/, 'add_node stopped before Phase 2');
is(scalar_query(3, "SELECT count(*) FROM spock.node"), '0', 'n3 has no spock node');
is(scalar_query(1, "SELECT count(*) FROM pg_replication_slots WHERE slot_name LIKE '%n3%'"),
   '0', 'n1 has no slot for n3');
ok(psql_ok(3, "DROP SCHEMA mr_skip"), 'mr_skip dropped on n3');

# --- The join ----------------------------------------------------------------

# In Phase 10, n1 and n2 each subscribe to n3, which pauses n3's apply
# workers while the slot is created on n3.  If the slots had to wait for
# add_node's own transaction, which runs five seconds per node, a short pause
# timeout on n3 would run out.  An apply worker that then commits makes the
# subscription fail, but only if a change arrives in that window, so the
# test looks for the timeout itself.
ok(psql_ok(3, "ALTER SYSTEM SET spock.pause_timeout = 4")
   && psql_ok(3, "SELECT pg_reload_conf()"),
   'spock.pause_timeout is 4s on n3');
my $n3_log_start = log_offset(3);

($rc, $out) = psql_capture(3,
    "CALL spock.add_node('n1', '" . dsn(1) . "', 'n3', '" . dsn(3) . "', "
    . "true, 'CA', 'USA', '{}'::jsonb)");
is($rc, 0, 'add_node of n3 succeeded') or diag($out);
unlike(log_since(3, $n3_log_start), qr/apply worker pause timed out/,
   'no apply worker pause on n3 ran out during the join');
like($out, qr/Replication sets on n3 match n1/, 'add_node reports that the sets match');
is(scalar_query(3, "SELECT string_agg(rs.set_name || ':' || c.relname, ',' ORDER BY c.relname) "
                 . "FROM (SELECT set_id, set_reloid AS oid FROM spock.replication_set_table "
                 . "      UNION ALL SELECT set_id, set_seqoid FROM spock.replication_set_seq) m "
                 . "JOIN spock.replication_set rs ON rs.set_id = m.set_id "
                 . "JOIN spock.local_node ln ON rs.set_nodeid = ln.node_id "
                 . "JOIN pg_class c ON c.oid = m.oid "
                 . "JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'mr_skip'"),
   'default:skip_seq,default:skip_t',
   'once mr_skip was gone, the join created and copied its table and sequence');

# --- The sets on n3 ------------------------------------------------------------

is(memberships(3), $n1_sets, 'n3 has the same memberships and row filter as n1');
is(scalar_query(3, "SELECT count(*) FROM spock.repset_diff('" . dsn(1) . "', '" . dsn(3) . "')"),
   '0', 'repset_diff finds no difference between n1 and n3');

# --- The initial copy follows the sets -----------------------------------------

is(scalar_query(3, "SELECT count(*) FROM public.mr_custom"), '2',
   'mr_custom, only in mr_set, was copied to n3');
is(scalar_query(3, "SELECT count(*) FROM public.mr_excluded"), '0',
   'mr_excluded, in no set, was not copied to n3');

# --- Replication after the join ----------------------------------------------

ok(psql_ok(1, "INSERT INTO public.mr_custom VALUES (2, 'after')"),
   'row added to mr_custom on n1 after the join');
ok(wait_for_scalar(3, "SELECT count(*) FROM public.mr_custom WHERE id = 2", '1'),
   'mr_custom row from n1 reached n3');

ok(psql_ok(3, "INSERT INTO public.mr_excluded VALUES (3, 'from n3')"),
   'row added to mr_excluded on n3');
ok(psql_ok(3, "INSERT INTO public.mr_filtered VALUES (3, 'from n3'), (300, 'from n3')"),
   'rows added to mr_filtered on n3, one past the filter');
ok(psql_ok(3, "INSERT INTO public.mr_custom VALUES (3, 'from n3')"),
   'row added to mr_custom on n3');

# n3 sends its changes in commit order, so once this last row has arrived
# on n1 the earlier ones have too, or were never sent.
ok(wait_for_scalar(1, "SELECT count(*) FROM public.mr_custom WHERE id = 3", '1'),
   'mr_custom row from n3 reached n1');
ok(wait_for_scalar(1, "SELECT count(*) FROM public.mr_filtered WHERE id = 3", '1'),
   'mr_filtered row inside the filter reached n1');
is(scalar_query(1, "SELECT count(*) FROM public.mr_filtered WHERE id = 300"), '0',
   'mr_filtered row outside the filter did not reach n1');
is(scalar_query(1, "SELECT count(*) FROM public.mr_excluded WHERE id = 3"), '0',
   'mr_excluded row did not leave n3');

destroy_cluster('Destroy replication set mirroring test cluster');

done_testing();
