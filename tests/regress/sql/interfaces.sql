
SELECT * FROM spock_regress_variables()
\gset

\c :provider_dsn
CREATE USER super2 SUPERUSER;

\c :subscriber_dsn
SELECT * FROM spock.node_add_interface('test_provider', 'super2', (SELECT provider_dsn FROM spock_regress_variables()) || ' user=super2');

SELECT * FROM spock.sub_alter_interface('test_subscription', 'super2');

DO $$
DECLARE
    stable int := 0;
BEGIN
    FOR i IN 1..600 LOOP
        IF EXISTS (SELECT 1 FROM spock.sub_show_status()
                    WHERE status = 'replicating') THEN
            stable := stable + 1;
            IF stable >= 10 THEN
                RETURN;
            END IF;
        ELSE
            stable := 0;
        END IF;
        PERFORM pg_sleep(0.1);
    END LOOP;
    RAISE EXCEPTION 'timed out waiting for the subscription to replicate';
END;$$;
SELECT subscription_name, status, provider_node, replication_sets, forward_origins FROM spock.sub_show_status();

\c :provider_dsn
SELECT plugin, slot_type, active FROM pg_replication_slots;
SELECT usename FROM pg_stat_replication WHERE application_name = 'test_subscription';

\c :subscriber_dsn
SELECT * FROM spock.sub_alter_interface('test_subscription', 'test_provider');

DO $$
DECLARE
    stable int := 0;
BEGIN
    FOR i IN 1..600 LOOP
        IF EXISTS (SELECT 1 FROM spock.sub_show_status()
                    WHERE status = 'replicating') THEN
            stable := stable + 1;
            IF stable >= 10 THEN
                RETURN;
            END IF;
        ELSE
            stable := 0;
        END IF;
        PERFORM pg_sleep(0.1);
    END LOOP;
    RAISE EXCEPTION 'timed out waiting for the subscription to replicate';
END;$$;
SELECT subscription_name, status, provider_node, replication_sets, forward_origins FROM spock.sub_show_status();

\c :provider_dsn
DROP USER super2;
SELECT plugin, slot_type, active FROM pg_replication_slots;
SELECT usename FROM pg_stat_replication WHERE application_name = 'test_subscription';
