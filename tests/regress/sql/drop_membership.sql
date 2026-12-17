-- A drop that takes a table or sequence out of a replication set uses the
-- RESTRICT or CASCADE of the statement that runs, not of an earlier one.
SELECT * FROM spock_regress_variables()
\gset

\c :provider_dsn

-- A set that no subscription uses, so nothing here reaches the subscriber.
SELECT count(*) FROM spock.repset_create('drop_membership');

CREATE ROLE drop_membership_owner;
GRANT CREATE ON SCHEMA public TO drop_membership_owner;

CREATE FUNCTION drop_membership_members(OUT relname text) RETURNS SETOF text
LANGUAGE sql AS $$
	SELECT t.relname::text FROM spock.tables t
	WHERE t.set_name = 'drop_membership'
	UNION ALL
	SELECT c.relname::text
	FROM spock.replication_set_seq s
	JOIN spock.replication_set r USING (set_id)
	JOIN pg_class c ON c.oid = s.set_seqoid
	WHERE r.set_name = 'drop_membership'
	ORDER BY 1;
$$;

CREATE FUNCTION drop_membership_setup() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
	CREATE TABLE public.dm_t1 (id int PRIMARY KEY, v text);
	CREATE TABLE public.dm_t2 (id int PRIMARY KEY, v text);
	ALTER TABLE public.dm_t1 OWNER TO drop_membership_owner;
	ALTER TABLE public.dm_t2 OWNER TO drop_membership_owner;
	PERFORM spock.repset_add_table('drop_membership', 'public.dm_t1');
	PERFORM spock.repset_add_table('drop_membership', 'public.dm_t2');
END;
$$;

-- DROP OWNED ... CASCADE in a new session, where no DROP ran before.  The
-- order of the notices of DROP OWNED is not fixed, so they are hidden.
SELECT drop_membership_setup();
SELECT * FROM drop_membership_members();
\c :provider_dsn
SHOW spock.enable_ddl_replication;
SET client_min_messages = warning;
DROP OWNED BY drop_membership_owner CASCADE;
RESET client_min_messages;
SELECT * FROM drop_membership_members();
SELECT count(*) FROM pg_class WHERE relname IN ('dm_t1', 'dm_t2');

-- DROP OWNED without CASCADE fails, also after a DROP ... CASCADE in the
-- session.
GRANT CREATE ON SCHEMA public TO drop_membership_owner;
SELECT drop_membership_setup();
CREATE TABLE public.dm_other (id int PRIMARY KEY);
\c :provider_dsn
DROP TABLE public.dm_other CASCADE;
-- The error names the first table it finds, so only its code is shown.
DO $$
BEGIN
	DROP OWNED BY drop_membership_owner;
EXCEPTION WHEN dependent_objects_still_exist THEN
	RAISE NOTICE 'DROP OWNED: %', SQLSTATE;
END;
$$;
DO $$
BEGIN
	DROP OWNED BY drop_membership_owner RESTRICT;
EXCEPTION WHEN dependent_objects_still_exist THEN
	RAISE NOTICE 'DROP OWNED RESTRICT: %', SQLSTATE;
END;
$$;
SELECT * FROM drop_membership_members();

-- DROP TABLE without CASCADE fails too.
\set VERBOSITY terse
DROP TABLE public.dm_t1;
\set VERBOSITY default
SELECT * FROM drop_membership_members();

-- A serial column: its drop also drops the sequence, which needs the
-- CASCADE of the ALTER TABLE when the sequence is in a replication set.
CREATE TABLE public.dm_serial (id serial, k int PRIMARY KEY);
SELECT spock.repset_add_seq('drop_membership', 'public.dm_serial_id_seq');
SELECT * FROM drop_membership_members();
CREATE TABLE public.dm_other (id int PRIMARY KEY);
\c :provider_dsn
DROP TABLE public.dm_other CASCADE;
\set VERBOSITY terse
ALTER TABLE public.dm_serial DROP COLUMN id;
ALTER TABLE public.dm_serial DROP COLUMN id CASCADE;
\set VERBOSITY default
SELECT * FROM drop_membership_members();
DROP TABLE public.dm_serial;

-- A column that a row filter uses: its drop takes the table out of the set
-- while the table stays, and needs CASCADE as well.
CREATE TABLE public.dm_filter (id int PRIMARY KEY, v int);
SELECT spock.repset_add_table('drop_membership', 'public.dm_filter',
	row_filter := 'v > 0');
CREATE TABLE public.dm_other (id int PRIMARY KEY);
\c :provider_dsn
\set VERBOSITY terse
DROP TABLE public.dm_other CASCADE;
ALTER TABLE public.dm_filter DROP COLUMN v;
\set VERBOSITY default
SELECT * FROM drop_membership_members();
-- With automatic DDL replication the statement counts as CASCADE.  It is
-- rolled back, so nothing is sent to the subscriber.
BEGIN;
SET LOCAL spock.enable_ddl_replication = on;
SET LOCAL client_min_messages = warning;
ALTER TABLE public.dm_filter DROP COLUMN v;
SELECT * FROM drop_membership_members();
ROLLBACK;
\set VERBOSITY terse
ALTER TABLE public.dm_filter DROP COLUMN v CASCADE;
\set VERBOSITY default
SELECT * FROM drop_membership_members();
DROP TABLE public.dm_filter;

-- A row filter can also refer to another table.  Dropping that one takes
-- the filtered table out of its set while it stays, so it needs CASCADE too.
CREATE TABLE public.dm_ref (id int PRIMARY KEY);
CREATE TABLE public.dm_reffilter (id int PRIMARY KEY, v int);
SELECT spock.repset_add_table('drop_membership', 'public.dm_reffilter',
	row_filter := $$'public.dm_ref'::regclass IS NOT NULL$$);
\c :provider_dsn
\set VERBOSITY terse
DROP TABLE public.dm_ref;
\set VERBOSITY default
SELECT * FROM drop_membership_members();
SELECT count(*) FROM pg_class WHERE relname = 'dm_ref';
\set VERBOSITY terse
DROP TABLE public.dm_ref CASCADE;
\set VERBOSITY default
SELECT * FROM drop_membership_members();
DROP TABLE public.dm_reffilter;

-- With automatic DDL replication, DROP OWNED stays on this node, and says
-- so.  It counts as CASCADE, as DROP TABLE does.
SELECT count(*) AS queued_before FROM spock.queue
\gset
SET spock.enable_ddl_replication = on;
SET client_min_messages = warning;
DROP OWNED BY drop_membership_owner;
RESET client_min_messages;
RESET spock.enable_ddl_replication;
SELECT count(*) - :queued_before AS queued FROM spock.queue;
SELECT * FROM drop_membership_members();
SELECT count(*) FROM pg_class WHERE relname IN ('dm_t1', 'dm_t2');

-- Clean up
DROP FUNCTION drop_membership_setup();
DROP FUNCTION drop_membership_members();
DROP ROLE drop_membership_owner;
SELECT spock.repset_drop('drop_membership');
