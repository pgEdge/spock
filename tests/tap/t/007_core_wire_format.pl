#!/usr/bin/env perl
#
# 007_core_wire_format.pl - values crossing between nodes in text form
#
# tier: pr
#
# Spock moves values between nodes as text in two places: the native
# protocol falls back to text whenever binary transfer is unavailable (a
# major version mismatch, or force_text_transfer on the subscription), and
# spock.progress.remote_commit_ts is read from a peer over libpq during
# subscription sync.  Nothing in either path negotiates the text format, so
# it follows whatever DateStyle and TimeZone each end runs with.  Under
# DateStyle 'SQL' the date order follows the sender's MDY/DMY setting: a
# receiver with the opposite setting reads a different day and raises
# nothing.  spock_connect_base() therefore pins datestyle=ISO,
# intervalstyle=postgres and extra_float_digits=3 on every peer
# connection, as core logical replication does.  TimeZone is deliberately
# not forced: under ISO a timestamptz carries its offset.
#
# The two nodes are configured to disagree as sharply as possible (provider
# 'SQL, MDY' in Asia/Tokyo, subscriber 'SQL, DMY' in UTC), the test first
# proves the hazard is live, then replicates rows whose MDY and DMY
# readings are both valid dates over force_text_transfer and asserts every
# datetime, interval and float value arrives unchanged.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster psql_or_bail scalar_query
                 set_guc sub_create sync_nodes);

# PGTZ/PGDATESTYLE in the environment would override the server settings
# for the test's own psql sessions and mask what it measures.
delete $ENV{PGTZ};
delete $ENV{PGDATESTYLE};

my $DS_PROVIDER   = 'SQL, MDY';
my $TZ_PROVIDER   = 'Asia/Tokyo';
my $DS_SUBSCRIBER = 'SQL, DMY';
my $TZ_SUBSCRIBER = 'UTC';

create_cluster(2, 'two-node cluster');

note('the nodes disagree on DateStyle and TimeZone');
# Server settings, not session ones: the sessions doing the rendering are
# the walsender on n1 and the apply worker on n2.
set_guc(1, 'DateStyle', $DS_PROVIDER);
set_guc(1, 'TimeZone', $TZ_PROVIDER);
set_guc(2, 'DateStyle', $DS_SUBSCRIBER);
set_guc(2, 'TimeZone', $TZ_SUBSCRIBER);

(my $ds_provider_squeezed   = $DS_PROVIDER)   =~ s/\s+//g;
(my $ds_subscriber_squeezed = $DS_SUBSCRIBER) =~ s/\s+//g;
is(scalar_query(1, 'SHOW DateStyle'), $ds_provider_squeezed,   "n1 DateStyle is $DS_PROVIDER");
is(scalar_query(2, 'SHOW DateStyle'), $ds_subscriber_squeezed, "n2 DateStyle is $DS_SUBSCRIBER");
is(scalar_query(1, 'SHOW TimeZone'), $TZ_PROVIDER,   "n1 TimeZone is $TZ_PROVIDER");
is(scalar_query(2, 'SHOW TimeZone'), $TZ_SUBSCRIBER, "n2 TimeZone is $TZ_SUBSCRIBER");

note('the hazard is live in this configuration');
# Without this a green run proves nothing: the assertions below could pass
# because the nodes happened to agree.  Only the date component is used: it
# isolates DateStyle and needs no zone abbreviation on either node.
my $render_n1 = scalar_query(1, "SELECT '2025-05-06 10:30:45+00'::timestamptz::text");
my $render_n2 = scalar_query(2, "SELECT '2025-05-06 10:30:45+00'::timestamptz::text");
isnt($render_n1, $render_n2, "the nodes render one instant differently (n1: $render_n1, n2: $render_n2)");

my $date_on_wire = scalar_query(1, "SELECT '2025-05-06'::date::text");
is($date_on_wire, '05/06/2025', "n1 renders 2025-05-06 as $date_on_wire");
is(scalar_query(2, "SELECT '$date_on_wire'::date - '2025-05-06'::date"), '30',
   "n2 reads $date_on_wire as a date 30 days away: the misreading under test is reachable");

note('a table covering every type that goes through the text path');
my $ddl = 'CREATE TABLE public.wire_fmt ('
        . 'id int PRIMARY KEY, '
        . 'ts timestamptz, '     # instant; the zone must survive
        . 'tsn timestamp, '      # wall clock; the date order must survive
        . 'd date, '             # date order only
        . 'iv interval, '        # IntervalStyle
        . 'f float8)';           # extra_float_digits
psql_or_bail(1, "SELECT spock.repset_create('wireset')");
psql_or_bail(2, "SELECT spock.repset_create('wireset')");
psql_or_bail(1, $ddl);
psql_or_bail(2, $ddl);
psql_or_bail(1, "SELECT spock.repset_remove_table('default', 'wire_fmt')");
psql_or_bail(1, "SELECT spock.repset_add_table('wireset', 'wire_fmt')");

# force_text_transfer takes the text path deterministically, without two
# PostgreSQL major versions.  spock_start_replication() then asks for
# neither internal nor binary base types, so decide_datum_transfer() has no
# branch left but text.
sub_create(2, 'sub_n2_n1', 1, repsets => ['wireset'], sync_structure => 0, sync_data => 0,
           extra => 'force_text_transfer := true');
is(scalar_query(2, "SELECT sub_force_text_transfer FROM spock.subscription WHERE sub_name = 'sub_n2_n1'"),
   't', 'force_text_transfer is recorded on the subscription, so transfer is text');

note('values whose MDY and DMY readings are both valid dates');
# Day <= 12 in every row, so a swapped date order produces another real
# date instead of an error.  A timestamptz is rendered in the provider's
# zone, so the day that goes on the wire is the one in Asia/Tokyo: every
# instant below is chosen so that its Tokyo date also has a day <= 12.
psql_or_bail(1, "INSERT INTO wire_fmt VALUES
    (1, '2025-05-06 10:30:45.123456+00', '2025-05-06 10:30:45.123456',
     '2025-05-06', '1 day 02:03:04', 1.2345678901234567),
    (2, '2025-01-11 23:59:59.999999+00', '2025-01-11 23:59:59.999999',
     '2025-01-11', '-3 days', 0.1),
    (3, '2025-11-02 01:30:00+00',        '2025-11-02 01:30:00',
     '2025-11-02', '00:00:01', -9.87654321e10)");
ok(sync_nodes(1, 2), 'the rows were applied over the text path');
is(scalar_query(2, 'SELECT count(*) FROM wire_fmt'), '3', 'all three rows reached n2');

# Compare instants, not rendered strings: epoch seconds carry no zone and
# no date order, so the comparison is immune to the settings under test.
for my $id (1 .. 3) {
    for my $col (['ts',  "extract(epoch FROM ts)::numeric::text",  'timestamptz replicated as the same instant'],
                 ['tsn', "extract(epoch FROM tsn)::numeric::text", 'timestamp replicated with the same date'],
                 ['d',   "to_char(d, 'YYYY-MM-DD')",                'date replicated unswapped'],
                 ['iv',  "extract(epoch FROM iv)::numeric::text",  'interval replicated intact'],
                 ['f',   "f::text",                                 'float8 replicated without losing digits']) {
        my ($name, $expr, $what) = @$col;
        my $src = scalar_query(1, "SELECT $expr FROM wire_fmt WHERE id = $id");
        my $dst = scalar_query(2, "SELECT $expr FROM wire_fmt WHERE id = $id");
        is($dst, $src, "row $id: $what ($src)");
    }
}

my $sum_sql =
    "SELECT md5(string_agg(
         id || '|' || extract(epoch FROM ts) || '|' ||
         extract(epoch FROM tsn) || '|' || to_char(d, 'YYYY-MM-DD') || '|' ||
         extract(epoch FROM iv) || '|' || f, ',' ORDER BY id))
     FROM wire_fmt";
is(scalar_query(2, $sum_sql), scalar_query(1, $sum_sql), 'the whole table matches between provider and subscriber');

destroy_cluster('teardown');
done_testing();
