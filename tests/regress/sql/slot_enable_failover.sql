-- spock.slot_enable_failover() runs from the 5.1.0 to 6.0.0 upgrade script,
-- under the executor of the script's statement.  Call it the same way from
-- PL/pgSQL, through SPI, so that its subtransactions must leave the caller's
-- resource owner in place for the statement to finish.
SELECT * FROM spock_regress_variables()
\gset

\c :provider_dsn
SET client_min_messages = 'warning';

CREATE EXTENSION spock;

SELECT 1 FROM pg_create_logical_replication_slot('spk_enable_failover',
                                                 'spock_output');

DO $$
BEGIN
	PERFORM spock.slot_enable_failover();
END
$$;

-- The failover column exists on PostgreSQL 17 and later only.
SELECT slot_name,
       coalesce((to_jsonb(s) ->> 'failover')::boolean, true) AS failover
FROM pg_replication_slots s
WHERE slot_name = 'spk_enable_failover';

SELECT pg_drop_replication_slot('spk_enable_failover');

DROP EXTENSION spock;
