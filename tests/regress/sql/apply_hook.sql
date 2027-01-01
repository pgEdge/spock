--
-- Test: the generic apply-side hook defaults to a no-op.
--
-- With no extension installed, spock_before_apply_hook is NULL, so the
-- apply-side INSERT, UPDATE and DELETE paths must behave exactly as before:
-- every change replicates, no row is lost, and no exception is logged.
--
SELECT * FROM spock_regress_variables()
\gset

\c :provider_dsn
SELECT spock.replicate_ddl($$
	CREATE TABLE public.apply_hook_dml (
		id integer PRIMARY KEY,
		data text
	);
$$);
SELECT * FROM spock.repset_add_table('default', 'apply_hook_dml');
SELECT spock.wait_slot_confirm_lsn(NULL, NULL);

\c :provider_dsn
INSERT INTO apply_hook_dml VALUES (1, 'a'), (2, 'b'), (3, 'c');
SELECT spock.wait_slot_confirm_lsn(NULL, NULL);
\c :subscriber_dsn
SELECT id, data FROM apply_hook_dml ORDER BY id;

\c :provider_dsn
UPDATE apply_hook_dml SET data = 'B' WHERE id = 2;
SELECT spock.wait_slot_confirm_lsn(NULL, NULL);
\c :subscriber_dsn
SELECT id, data FROM apply_hook_dml ORDER BY id;

\c :provider_dsn
DELETE FROM apply_hook_dml WHERE id = 3;
SELECT spock.wait_slot_confirm_lsn(NULL, NULL);
\c :subscriber_dsn
SELECT id, data FROM apply_hook_dml ORDER BY id;

-- No exceptions were logged for any of the three operations.
\c :subscriber_dsn
SELECT count(*) AS exception_rows FROM spock.exception_log;
