-- Parameters the output plugin parses at startup
SELECT * FROM spock_regress_variables()
\gset

\c :provider_dsn
SELECT 'init' FROM pg_create_logical_replication_slot('output_params', 'spock_output');

-- spock.replicate_only_table needs exactly schema.table
SELECT count(*) FROM pg_logical_slot_peek_changes('output_params', NULL, NULL,
	'min_proto_version', '4', 'max_proto_version', '5',
	'startup_params_format', '1', 'proto_format', 'json',
	'spock.replication_set_names', 'default',
	'spock.replicate_only_table', 'basic_dml');
SELECT count(*) FROM pg_logical_slot_peek_changes('output_params', NULL, NULL,
	'min_proto_version', '4', 'max_proto_version', '5',
	'startup_params_format', '1', 'proto_format', 'json',
	'spock.replication_set_names', 'default',
	'spock.replicate_only_table', 'regression.public.basic_dml');
SELECT count(*) >= 0 FROM pg_logical_slot_peek_changes('output_params', NULL, NULL,
	'min_proto_version', '4', 'max_proto_version', '5',
	'startup_params_format', '1', 'proto_format', 'json',
	'spock.replication_set_names', 'default',
	'spock.replicate_only_table', 'public.basic_dml');

SELECT pg_drop_replication_slot('output_params');
