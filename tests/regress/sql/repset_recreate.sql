-- A replication set that is dropped and created again under the same name
SELECT * FROM spock_regress_variables()
\gset

\c :provider_dsn

-- CONTEXT of messages raised while decoding carries an LSN
\set SHOW_CONTEXT never

SELECT 'init' FROM pg_create_logical_replication_slot('repset_recreate_slot', 'spock_output');

CREATE TABLE public.repset_recreate_tbl (id integer PRIMARY KEY);

SELECT * FROM spock.repset_create('repset_recreate');
SELECT * FROM spock.repset_add_table('repset_recreate', 'public.repset_recreate_tbl');
INSERT INTO public.repset_recreate_tbl VALUES (1);

SELECT * FROM spock.repset_drop('repset_recreate');
INSERT INTO public.repset_recreate_tbl VALUES (2);

-- while the set does not exist, a stream that uses it cannot start
SELECT count(*) FROM pg_logical_slot_peek_changes('repset_recreate_slot', NULL, NULL, 'min_proto_version', '4', 'max_proto_version', '5', 'startup_params_format', '1', 'proto_format', 'json', 'spock.replication_set_names', 'repset_recreate');

-- the set exists again but the table is not in it yet
SELECT * FROM spock.repset_create('repset_recreate', replicate_delete := false);
INSERT INTO public.repset_recreate_tbl VALUES (3);

SELECT * FROM spock.repset_add_table('repset_recreate', 'public.repset_recreate_tbl');
INSERT INTO public.repset_recreate_tbl VALUES (4);
DELETE FROM public.repset_recreate_tbl WHERE id = 4;

-- The stream starts again and passes the old drop with a warning.  Rows 1
-- and 4 were written with the table in the set; rows 2 and 3 were not.  The
-- delete of row 4 is not sent, as the set created again does not replicate
-- deletes.
SELECT data::json->>'action' AS action, data::json->'newtuple' AS newtuple FROM pg_logical_slot_get_changes('repset_recreate_slot', NULL, NULL, 'min_proto_version', '4', 'max_proto_version', '5', 'startup_params_format', '1', 'proto_format', 'json', 'spock.replication_set_names', 'repset_recreate') WHERE data LIKE '%"repset_recreate_tbl"%';

-- nothing is left to send, and the drop is not seen again
SELECT count(*) FROM pg_logical_slot_get_changes('repset_recreate_slot', NULL, NULL, 'min_proto_version', '4', 'max_proto_version', '5', 'startup_params_format', '1', 'proto_format', 'json', 'spock.replication_set_names', 'repset_recreate') WHERE data LIKE '%"repset_recreate_tbl"%';

SELECT * FROM spock.repset_drop('repset_recreate');
DROP TABLE public.repset_recreate_tbl;
SELECT 'drop' FROM pg_drop_replication_slot('repset_recreate_slot');
