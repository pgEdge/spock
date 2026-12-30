#!/usr/bin/env perl
#
# 009_core_replication_repair.pl - local-only changes with spock.repair_mode()
#
# tier: pr
#
# spock.repair_mode(true) writes a marker into WAL that tells the output
# plugin to drop every change that follows until the matching
# repair_mode(false) marker or the end of the transaction, and sets the
# internal spock.replication_repair_mode parameter for the rest of the
# transaction so that AutoDDL stays out of the way as well.  It is the tool
# for fixing one node without the fix spreading to its peers.
#
# The test drives a two-node cluster with a subscription n2 <- n1 and
# asserts the parameter's metadata and that it cannot be set directly,
# that repair_mode() returns an LSN and flips the parameter for the
# transaction only, that it records events, that rows written in repair
# mode stay on n1 while rows written after repair_mode(false) in the same
# transaction replicate, that DDL in repair mode is neither queued nor
# added to a replication set, and that ordinary replication is unaffected
# afterwards.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster psql psql_or_bail psql_fails
                 scalar_query sub_create sync_nodes poll_query_until);

create_cluster(2, 'two-node cluster');

my $guc = 'spock.replication_repair_mode';

note('the internal parameter');
is(scalar_query(1, "SHOW $guc"), 'off', "$guc is off by default");
is(scalar_query(1, "SELECT context FROM pg_settings WHERE name = '$guc'"), 'internal',
   "$guc is internal");
psql_fails(1, "SET $guc = on", qr/cannot be changed/, "$guc cannot be set directly");

note('repair_mode() switches the parameter for the transaction');
like(scalar_query(1, "SELECT spock.repair_mode(true)"), qr{^[0-9A-F]+/[0-9A-F]+$}i,
     'repair_mode(true) returns the LSN of its marker');
is(scalar_query(1, "SELECT current_setting('$guc') FROM spock.repair_mode(true)"), 'on',
   "$guc reads on inside the transaction after repair_mode(true)");
is(scalar_query(1, "SHOW $guc"), 'off', "$guc is off again in the next transaction");
is(scalar_query(1, "BEGIN;\n\\o /dev/null\nSELECT spock.repair_mode(true);\nSELECT spock.repair_mode(false);\n\\o\nSHOW $guc"),
   'off', 'repair_mode(false) switches it back within the transaction');

note('events');
psql_or_bail(1, "SELECT spock.reset_events()");
psql_or_bail(1, "BEGIN; SELECT spock.repair_mode(true); SELECT spock.repair_mode(false); COMMIT");
is(scalar_query(1, "SELECT string_agg(event_type || ':' || severity || ':' || detail, ';' ORDER BY event_id) " .
                   "FROM spock.events WHERE event_type LIKE 'repair_mode_%'"),
   'repair_mode_enabled:warning:repairmodeswitchedon;repair_mode_disabled:info:repairmodeswitchedoff',
   'enabling and disabling repair mode are recorded as events');
is(scalar_query(1, "SELECT count(*) FROM spock.events WHERE event_type = 'repair_mode_enabled' AND lsn IS NOT NULL"),
   '1', 'the event carries the LSN of the marker');

note('rows written in repair mode stay local');
my $ddl = "CREATE TABLE public.repair_rows (id int PRIMARY KEY, v text)";
psql_or_bail(1, $ddl);
psql_or_bail(2, $ddl);
# AutoDDL queues its statements into default_insert_only.
sub_create(2, 'sub_n2_n1', 1, repsets => ['default', 'default_insert_only'], sync_structure => 0, sync_data => 0);

psql_or_bail(1, "INSERT INTO repair_rows VALUES (1, 'before_repair')");
ok(sync_nodes(1, 2), 'a plain row replicates before any repair');
is(scalar_query(2, "SELECT v FROM repair_rows WHERE id = 1"), 'before_repair', 'the plain row is on n2');

psql_or_bail(1, "BEGIN;
    SELECT spock.repair_mode(true);
    INSERT INTO repair_rows VALUES (2, 'repair_only');
    UPDATE repair_rows SET v = 'repaired' WHERE id = 1;
    COMMIT");
psql_or_bail(1, "INSERT INTO repair_rows VALUES (3, 'after_repair')");
ok(sync_nodes(1, 2), 'n2 caught up past the repair transaction');
is(scalar_query(1, "SELECT string_agg(id || ':' || v, ',' ORDER BY id) FROM repair_rows"),
   '1:repaired,2:repair_only,3:after_repair', 'n1 has the repaired rows');
is(scalar_query(2, "SELECT string_agg(id || ':' || v, ',' ORDER BY id) FROM repair_rows"),
   '1:before_repair,3:after_repair', 'n2 received neither the repair insert nor the repair update');

note('repair_mode(false) resumes replication within the transaction');
psql_or_bail(1, "BEGIN;
    SELECT spock.repair_mode(true);
    INSERT INTO repair_rows VALUES (4, 'repair_only');
    SELECT spock.repair_mode(false);
    INSERT INTO repair_rows VALUES (5, 'shipped');
    COMMIT");
ok(sync_nodes(1, 2), 'n2 caught up past the mixed transaction');
is(scalar_query(2, "SELECT string_agg(id::text, ',' ORDER BY id) FROM repair_rows WHERE id IN (4, 5)"),
   '5', 'only the row written after repair_mode(false) reached n2');

note('DDL in repair mode is neither queued nor added to a replication set');
my $queued_before = scalar_query(1, "SELECT count(*) FROM spock.queue");
psql_or_bail(1, "BEGIN;
    SELECT spock.repair_mode(true);
    CREATE TABLE public.repair_ddl (id int PRIMARY KEY);
    COMMIT");
is(scalar_query(1, "SELECT count(*) FROM pg_tables WHERE tablename = 'repair_ddl'"), '1',
   'the table was created on n1');
is(scalar_query(1, "SELECT count(*) FROM spock.queue") - $queued_before, 0,
   'the CREATE TABLE was not queued for replication');
is(scalar_query(1, "SELECT count(*) FROM spock.tables WHERE relname = 'repair_ddl' AND set_name IS NOT NULL"),
   '0', 'the table was not added to any replication set');
psql_or_bail(1, "INSERT INTO repair_rows VALUES (6, 'fence')");
ok(sync_nodes(1, 2), 'n2 caught up past the DDL transaction');
is(scalar_query(2, "SELECT count(*) FROM pg_tables WHERE tablename = 'repair_ddl'"), '0',
   'the table never reached n2');

note('replication is unaffected afterwards');
psql_or_bail(1, "CREATE TABLE public.normal_ddl (id int PRIMARY KEY)");
psql_or_bail(1, "INSERT INTO normal_ddl VALUES (1)");
ok(sync_nodes(1, 2), 'n2 caught up with the later DDL and DML');
is(scalar_query(2, "SELECT count(*) FROM normal_ddl"), '1', 'DDL and rows outside repair mode replicate as before');
is(scalar_query(2, "SELECT status FROM spock.sub_show_status('sub_n2_n1')"), 'replicating',
   'the subscription is still replicating');

destroy_cluster('teardown');
done_testing();
