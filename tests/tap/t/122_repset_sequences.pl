#!/usr/bin/env perl
#
# 122_repset_sequences.pl - sequences in replication sets and sync_seq()
#
# tier: pr
#
# A sequence in a replication set is replicated by value: sync_seq() (and
# repset_add_seq() with synchronize_data) records last_value + cache_size in
# spock.sequence_state and queues a message that sets the subscriber's
# sequence to that value, so values handed out on the subscriber stay ahead
# of the provider's.  The test adds sequences to a subscribed set, asserts
# the catalog rows, the value the subscriber's sequence takes after each
# sync, add_all_seqs over a schema, removal (which also drops the state row)
# and the refusals for things that are not replicated sequences.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster
                 psql_or_bail psql_fails scalar_query sub_create
                 poll_query_until sync_nodes);

create_cluster(2, 'two-node cluster, DDL replication off',
               extra_conf => "spock.enable_ddl_replication = off\nspock.include_ddl_repset = off");

for my $n (1, 2) {
    psql_or_bail($n, "CREATE SEQUENCE public.seq_a; CREATE SEQUENCE public.seq_b; " .
                     "CREATE SCHEMA seqs; CREATE SEQUENCE seqs.s1; CREATE SEQUENCE seqs.s2; " .
                     "CREATE TABLE seqs.t (id int PRIMARY KEY)");
}
psql_or_bail(1, "SELECT spock.repset_create('rs_seq')");
sub_create(2, 'sub_n2_n1', 1, repsets => ['rs_seq'], sync_structure => 0, sync_data => 0);

sub last_value { scalar_query($_[0], "SELECT last_value FROM $_[1]") }
sub state_row  { scalar_query(1, "SELECT format('%s|%s', cache_size, last_value) FROM spock.sequence_state " .
                                 "WHERE seqoid = '$_[0]'::regclass") }

note('repset_add_seq');

is(scalar_query(1, "SELECT spock.repset_add_seq('rs_seq', 'public.seq_a')"), 't',
   'repset_add_seq returns true');
is(scalar_query(1, "SELECT count(*) FROM spock.replication_set_seq WHERE set_seqoid = 'public.seq_a'::regclass"),
   '1', 'the sequence is a member of the set');
is(state_row('public.seq_a'), '1000|1', 'sequence_state starts with a cache of 1000 at the current value');
is(scalar_query(1, "SELECT sequence_count FROM spock.replication_set_status WHERE set_name = 'rs_seq'"),
   '1', 'replication_set_status counts the sequence');

note('sync_seq moves the subscriber ahead of the provider');

psql_or_bail(1, "SELECT nextval('public.seq_a') FROM generate_series(1, 5)");
is(last_value(1, 'public.seq_a'), '5', 'the provider handed out five values');
is(scalar_query(1, "SELECT spock.sync_seq('public.seq_a')"), 't', 'sync_seq returns true');
is(state_row('public.seq_a'), '1000|1005', 'sequence_state advanced to last_value + cache_size');
ok(sync_nodes(1, 2), 'the subscriber applied the queue');
is(last_value(2, 'public.seq_a'), '1005', 'the subscriber sequence was set to that value');
is(scalar_query(2, "SELECT nextval('public.seq_a')"), '1006',
   'the next value on the subscriber is beyond the provider\'s cache');

psql_or_bail(1, "SELECT nextval('public.seq_a') FROM generate_series(1, 20)");
psql_or_bail(1, "SELECT spock.sync_seq('public.seq_a')");
ok(sync_nodes(1, 2), 'the subscriber applied the second sync');
is(last_value(2, 'public.seq_a'), '1025', 'a later sync moves the subscriber further');

note('repset_add_seq with synchronize_data');

psql_or_bail(1, "SELECT nextval('public.seq_b') FROM generate_series(1, 7)");
is(scalar_query(1, "SELECT spock.repset_add_seq('rs_seq', 'public.seq_b', true)"), 't',
   'repset_add_seq with synchronize_data returns true');
ok(sync_nodes(1, 2), 'the subscriber applied the queue');
is(last_value(2, 'public.seq_b'), '7', 'synchronize_data sends the current value right away');

note('repset_add_all_seqs');

is(scalar_query(1, "SELECT spock.repset_add_all_seqs('rs_seq', ARRAY['seqs'])"), 't',
   'repset_add_all_seqs returns true');
is(scalar_query(1, "SELECT string_agg(set_seqoid::text, ',' ORDER BY set_seqoid::text) " .
                   "FROM spock.replication_set_seq WHERE set_seqoid::text LIKE 'seqs.%'"),
   'seqs.s1,seqs.s2', 'every sequence of the schema is a member, the table is not');
psql_or_bail(1, "SELECT nextval('seqs.s2') FROM generate_series(1, 3); SELECT spock.sync_seq('seqs.s2')");
ok(sync_nodes(1, 2), 'the subscriber applied the queue');
is(last_value(2, 'seqs.s2'), '1003', 'a collected sequence replicates');

note('repset_remove_seq and refusals');

psql_fails(1, "SELECT spock.sync_seq('seqs.t')", qr/"t" is not a sequence/,
           'sync_seq on a table is refused');
is(scalar_query(1, "SELECT spock.repset_remove_seq('rs_seq', 'public.seq_b')"), 't',
   'repset_remove_seq returns true');
is(scalar_query(1, "SELECT count(*) FROM spock.replication_set_seq WHERE set_seqoid = 'public.seq_b'::regclass"),
   '0', 'the sequence is no longer a member');
is(scalar_query(1, "SELECT count(*) FROM spock.sequence_state WHERE seqoid = 'public.seq_b'::regclass"),
   '0', 'its sequence_state row is gone');
psql_fails(1, "SELECT spock.sync_seq('public.seq_b')", qr/"seq_b" is not a replicated sequence/,
           'sync_seq on a removed sequence is refused');
psql_fails(1, "SELECT spock.repset_remove_seq('rs_seq', 'public.seq_b')", qr/not found/,
           'removing a sequence that is not a member is refused');
psql_or_bail(1, "SELECT nextval('public.seq_b') FROM generate_series(1, 100)");
psql_or_bail(1, "SELECT nextval('seqs.s1'); SELECT spock.sync_seq('seqs.s1')");
ok(sync_nodes(1, 2), 'the subscriber applied the queue');
is(last_value(2, 'public.seq_b'), '7', 'a removed sequence is not synchronised any more');

destroy_cluster('teardown');
done_testing();
