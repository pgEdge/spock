#!/usr/bin/env perl
#
# 201_sync_sequence.pl - synchronisation of sequence values to a subscriber
#
# tier: pr
#
# A sequence in a replication set is not replicated call by call.  Its
# value travels as a queued message: spock.sync_seq() sends the provider's
# last_value plus the cache size kept in spock.sequence_state, and
# repset_add_seq(..., synchronize_data := true) sends the current value
# when the sequence is added.  The subscriber applies it with setval(), so
# the next value it hands out lies beyond everything the provider has used.
# The test drives one provider and one subscriber and asserts the state
# table, the errors for a table and for a sequence outside every set, the
# value the subscriber ends up with after sync_seq() and after an add with
# synchronize_data, that a sequence in a set the subscriber does not take
# stays untouched, and that removing the sequence from its set drops its
# state.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster sub_create psql_or_bail
                 psql_fails scalar_query sync_nodes);

create_cluster(2, 'two-node cluster');
sub_create(2, 'sub_n2_n1', 1, sync_structure => 0, sync_data => 0);

psql_or_bail(1, "CREATE SEQUENCE seq_a");
psql_or_bail(1, "CREATE SEQUENCE seq_b");
psql_or_bail(1, "CREATE TABLE seq_tab (id int PRIMARY KEY)");
ok(sync_nodes(1, 2), 'the sequences reach the subscriber');
is(scalar_query(2, "SELECT count(*) FROM pg_class WHERE relkind = 'S' " .
                   "AND relname IN ('seq_a', 'seq_b')"), '2',
   'both sequences exist on the subscriber');

note('errors');
psql_fails(1, "SELECT spock.sync_seq('seq_a')",
           qr/"seq_a" is not a replicated sequence/,
           'sync_seq() refuses a sequence that is in no replication set');
psql_fails(1, "SELECT spock.sync_seq('seq_tab')",
           qr/"seq_tab" is not a sequence/,
           'sync_seq() refuses a table');

note('adding a sequence to a set');
psql_or_bail(1, "SELECT spock.repset_add_seq('default', 'seq_a')");
is(scalar_query(1, "SELECT cache_size || ':' || last_value " .
                   "FROM spock.sequence_state WHERE seqoid = 'seq_a'::regclass"),
   '1000:1', 'the state row starts at the current value with a cache of 1000');
ok(sync_nodes(1, 2), 'the subscriber has applied everything so far');
is(scalar_query(2, "SELECT last_value || ':' || is_called FROM seq_a"), '1:false',
   'adding without synchronize_data sends nothing');

note('sync_seq() after the provider consumed values');
psql_or_bail(1, "SELECT nextval('seq_a') FROM generate_series(1, 50)");
is(scalar_query(1, "SELECT last_value FROM seq_a"), '50',
   'the provider used 50 values');
is(scalar_query(1, "SELECT spock.sync_seq('seq_a')"), 't', 'sync_seq() returns true');
is(scalar_query(1, "SELECT last_value FROM spock.sequence_state " .
                   "WHERE seqoid = 'seq_a'::regclass"), '1050',
   'the state advances to the last value plus the cache');
ok(sync_nodes(1, 2), 'the subscriber has applied the sequence message');
is(scalar_query(2, "SELECT last_value || ':' || is_called FROM seq_a"), '1050:true',
   'the subscriber sequence is set to the last value plus the cache');
is(scalar_query(2, "SELECT nextval('seq_a')"), '1051',
   'the subscriber hands out values beyond everything the provider used');
is(scalar_query(1, "SELECT last_value FROM seq_a"), '50',
   'the provider sequence itself is not moved');

note('repset_add_seq() with synchronize_data');
psql_or_bail(1, "SELECT nextval('seq_b') FROM generate_series(1, 10)");
psql_or_bail(1, "SELECT spock.repset_add_seq('default', 'seq_b', true)");
ok(sync_nodes(1, 2), 'the subscriber has applied the add');
is(scalar_query(2, "SELECT last_value || ':' || is_called FROM seq_b"), '10:true',
   'adding with synchronize_data sends the current value');

note('a sequence in a set the subscriber does not take');
psql_or_bail(1, "SELECT spock.repset_create('other_set')");
psql_or_bail(1, "CREATE SEQUENCE seq_c");
ok(sync_nodes(1, 2), 'the third sequence reaches the subscriber');
psql_or_bail(1, "SELECT spock.repset_add_seq('other_set', 'seq_c')");
psql_or_bail(1, "SELECT nextval('seq_c') FROM generate_series(1, 5)");
psql_or_bail(1, "SELECT spock.sync_seq('seq_c')");
is(scalar_query(1, "SELECT last_value FROM spock.sequence_state " .
                   "WHERE seqoid = 'seq_c'::regclass"), '1005',
   'the provider records the sync');
ok(sync_nodes(1, 2), 'the subscriber has applied everything after it');
is(scalar_query(2, "SELECT last_value || ':' || is_called FROM seq_c"), '1:false',
   'the message of a set the subscriber does not take is not applied');

note('removing a sequence from its set');
psql_or_bail(1, "SELECT spock.repset_remove_seq('default', 'seq_a')");
is(scalar_query(1, "SELECT count(*) FROM spock.sequence_state " .
                   "WHERE seqoid = 'seq_a'::regclass"), '0',
   'the state row goes with the last set membership');
psql_fails(1, "SELECT spock.sync_seq('seq_a')",
           qr/"seq_a" is not a replicated sequence/,
           'sync_seq() refuses the removed sequence');

destroy_cluster('teardown');
done_testing();
