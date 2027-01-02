--
-- Test: exception in the first transaction after the apply worker connects.
--
-- The startup message arrives just before the first transaction and has no
-- remote_insert_lsn.  The in-process exception replay must handle that
-- transaction without restarting the apply worker.
--
SELECT * FROM spock_regress_variables()
\gset

\c :provider_dsn
SELECT spock.replicate_ddl($$
  CREATE TABLE public.efx_t1 (id integer PRIMARY KEY, v text);
$$);
SELECT spock.repset_add_table('default', 'efx_t1');
INSERT INTO efx_t1 VALUES (0, 'ok');
SELECT spock.sync_event() AS sync_lsn \gset

\c :subscriber_dsn
CALL spock.wait_for_sync_event(NULL, 'test_provider', :'sync_lsn', 30);
SELECT * FROM efx_t1;

TRUNCATE spock.exception_log;
ALTER SYSTEM SET spock.exception_behaviour = 'discard';
SELECT pg_reload_conf();

-- Only the subscriber rejects the row
ALTER TABLE efx_t1 ADD CONSTRAINT efx_t1_v_check CHECK (v <> 'bad');

-- Restart the apply worker so that the next transaction is its first one
SELECT spock.sub_disable('test_subscription', true);
DO $$
BEGIN
	FOR i IN 1..300 LOOP
		PERFORM pg_stat_clear_snapshot();
		EXIT WHEN NOT EXISTS (SELECT 1 FROM pg_stat_activity
							  WHERE datname = current_database()
								AND application_name LIKE 'spock apply %');
		PERFORM pg_sleep(0.1);
	END LOOP;
END;
$$;
SELECT spock.sub_enable('test_subscription', true);
DO $$
BEGIN
	FOR i IN 1..300 LOOP
		PERFORM pg_stat_clear_snapshot();
		EXIT WHEN EXISTS (SELECT 1 FROM pg_stat_activity
						  WHERE datname = current_database()
							AND application_name LIKE 'spock apply %');
		PERFORM pg_sleep(0.1);
	END LOOP;
END;
$$;
SELECT pid AS apply_pid FROM pg_stat_activity
WHERE datname = current_database() AND application_name LIKE 'spock apply %'
\gset

\c :provider_dsn
BEGIN;
INSERT INTO efx_t1 VALUES (1, 'good');
INSERT INTO efx_t1 VALUES (2, 'bad');
COMMIT;
SELECT spock.sync_event() AS sync_lsn \gset

\c :subscriber_dsn
CALL spock.wait_for_sync_event(NULL, 'test_provider', :'sync_lsn', 30);

-- The row that failed is discarded, the other one is applied
SELECT * FROM efx_t1 ORDER BY id;
SELECT table_name, operation, (error_message <> '') AS has_error
FROM spock.exception_log
ORDER BY command_counter;

-- The same apply worker handled the exception
SELECT count(*) AS same_worker FROM pg_stat_activity
WHERE pid = :apply_pid AND application_name LIKE 'spock apply %';

-- Cleanup
ALTER SYSTEM RESET spock.exception_behaviour;
SELECT pg_reload_conf();
TRUNCATE spock.exception_log;

\c :provider_dsn
SELECT spock.replicate_ddl($$
  DROP TABLE IF EXISTS public.efx_t1 CASCADE;
$$);
