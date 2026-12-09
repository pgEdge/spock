-- Dropping a table or sequence takes it out of its replication sets, whatever
-- statement drops it and with or without CASCADE.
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
SET client_min_messages = warning;
DROP OWNED BY drop_membership_owner CASCADE;
RESET client_min_messages;
SELECT * FROM drop_membership_members();
SELECT count(*) FROM pg_class WHERE relname IN ('dm_t1', 'dm_t2');

-- DROP OWNED ... RESTRICT, also after a DROP ... CASCADE in the session.
GRANT CREATE ON SCHEMA public TO drop_membership_owner;
SELECT drop_membership_setup();
CREATE TABLE public.dm_other (id int PRIMARY KEY);
\c :provider_dsn
DROP TABLE public.dm_other CASCADE;
SET client_min_messages = warning;
DROP OWNED BY drop_membership_owner RESTRICT;
RESET client_min_messages;
SELECT * FROM drop_membership_members();
SELECT count(*) FROM pg_class WHERE relname IN ('dm_t1', 'dm_t2');

-- DROP TABLE without CASCADE.
GRANT CREATE ON SCHEMA public TO drop_membership_owner;
SELECT drop_membership_setup();
\c :provider_dsn
SHOW spock.enable_ddl_replication;
DROP TABLE public.dm_t1;
SELECT * FROM drop_membership_members();

-- A serial column: its drop also drops the sequence.
CREATE TABLE public.dm_serial (id serial, k int PRIMARY KEY);
SELECT spock.repset_add_seq('drop_membership', 'public.dm_serial_id_seq');
SELECT * FROM drop_membership_members();
\c :provider_dsn
ALTER TABLE public.dm_serial DROP COLUMN id;
SELECT * FROM drop_membership_members();
DROP TABLE public.dm_serial;

-- A column that a row filter uses is different: the table stays, so its
-- drop needs the CASCADE of the statement, and only of that statement.
CREATE TABLE public.dm_filter (id int PRIMARY KEY, v int, spare int);
SELECT spock.repset_add_table('drop_membership', 'public.dm_filter',
	row_filter := 'v > 0');
CREATE TABLE public.dm_other (id int PRIMARY KEY);
\c :provider_dsn
\set VERBOSITY terse
DROP TABLE public.dm_other CASCADE;
ALTER TABLE public.dm_filter DROP COLUMN v;
-- The CASCADE of another command in the statement does not count.
ALTER TABLE public.dm_filter DROP COLUMN spare CASCADE, DROP COLUMN v;
-- Automatic DDL replication does not add a CASCADE.
SET spock.enable_ddl_replication = on;
ALTER TABLE public.dm_filter DROP COLUMN v;
RESET spock.enable_ddl_replication;
\set VERBOSITY default
SELECT * FROM drop_membership_members();
SELECT count(*) FROM pg_attribute
WHERE attrelid = 'public.dm_filter'::regclass AND attname = 'spare';
\c :provider_dsn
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
SET spock.enable_ddl_replication = on;
DROP TABLE public.dm_ref;
RESET spock.enable_ddl_replication;
\set VERBOSITY default
SELECT * FROM drop_membership_members();
SELECT count(*) FROM pg_class WHERE relname = 'dm_ref';
\set VERBOSITY terse
DROP TABLE public.dm_ref CASCADE;
\set VERBOSITY default
SELECT * FROM drop_membership_members();
DROP TABLE public.dm_reffilter;

-- The sequence of a serial column goes with the column.  When a row filter
-- of another table uses the sequence, the CASCADE has to be on that column.
CREATE TABLE public.dm_owner (id serial, k int PRIMARY KEY, spare int);
CREATE TABLE public.dm_seqfilter (id int PRIMARY KEY);
SELECT spock.repset_add_table('drop_membership', 'public.dm_seqfilter',
	row_filter := $$'public.dm_owner_id_seq'::regclass IS NOT NULL$$);
\c :provider_dsn
\set VERBOSITY terse
ALTER TABLE public.dm_owner DROP COLUMN id, DROP COLUMN spare CASCADE;
\set VERBOSITY default
SELECT * FROM drop_membership_members();
\set VERBOSITY terse
ALTER TABLE public.dm_owner DROP COLUMN id CASCADE, DROP COLUMN spare;
\set VERBOSITY default
SELECT * FROM drop_membership_members();
DROP TABLE public.dm_owner;
DROP TABLE public.dm_seqfilter;

-- With automatic DDL replication, DROP OWNED stays on this node, and says so.
SELECT count(*) AS queued_before FROM spock.queue
\gset
SET spock.enable_ddl_replication = on;
SET client_min_messages = warning;
DROP OWNED BY drop_membership_owner CASCADE;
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
