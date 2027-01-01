-- spock.replay_exception(): re-apply logged row exceptions
SET timezone = 'UTC';

-- The replay functions ship as real extension members, not as a phantom
-- "exception-replay" version picked up by the Makefile DATA wildcard.
SELECT count(*) AS phantom_versions
  FROM pg_available_extension_versions
 WHERE name = 'spock' AND version = 'exception-replay';

CREATE TABLE replay_t (id int PRIMARY KEY, val text);

-- A synthetic remote origin stands in for the node the logged change came
-- from.
SELECT pg_replication_origin_create('replay_test_origin') AS roident \gset

INSERT INTO spock.exception_log (
    remote_origin, remote_commit_ts, command_counter, retry_errored_at,
    remote_xid, local_origin, local_commit_ts, table_schema, table_name,
    operation, local_tup, remote_old_tup, remote_new_tup,
    ddl_statement, ddl_user, error_message)
VALUES (
    :roident, '2026-01-01 00:00:00+00', 1, '2026-01-01 00:00:01+00',
    100, NULL, NULL, 'public', 'replay_t',
    'INSERT', NULL, NULL,
    '[{"attname": "id", "atttype": "int4", "value": 1},
      {"attname": "val", "atttype": "text", "value": "from-remote"}]'::jsonb,
    NULL, NULL, 'update or delete on table "replay_t" violates foreign key constraint');

-- Dry run: reports the change without applying it.
SELECT * FROM spock.replay_exception('replay_t', true);
SELECT count(*) AS still_logged FROM spock.exception_log
 WHERE table_name = 'replay_t';

-- Replay: applies the stored INSERT and consumes the log row.
SELECT * FROM spock.replay_exception('replay_t');
SELECT * FROM replay_t ORDER BY id;
SELECT count(*) AS log_empty FROM spock.exception_log
 WHERE table_name = 'replay_t';

-- The replayed commit carries the remote origin, so conflict resolution
-- sees it as a remote change rather than a fresh local write.
SELECT roident = :roident AS replay_attributed_to_remote
  FROM pg_xact_commit_timestamp_origin((SELECT xmin FROM replay_t WHERE id = 1));

-- A newer local change is not rolled back by an older stored change.
UPDATE replay_t SET val = 'local-newer' WHERE id = 1;

INSERT INTO spock.exception_log (
    remote_origin, remote_commit_ts, command_counter, retry_errored_at,
    remote_xid, local_origin, local_commit_ts, table_schema, table_name,
    operation, local_tup, remote_old_tup, remote_new_tup,
    ddl_statement, ddl_user, error_message)
VALUES (
    :roident, '2026-01-01 00:00:05+00', 2, '2026-01-01 00:00:06+00',
    101, NULL, NULL, 'public', 'replay_t',
    'UPDATE', NULL,
    '[{"attname": "id", "atttype": "int4", "value": 1},
      {"attname": "val", "atttype": "text", "value": "from-remote"}]'::jsonb,
    '[{"attname": "id", "atttype": "int4", "value": 1},
      {"attname": "val", "atttype": "text", "value": "remote-older"}]'::jsonb,
    NULL, NULL, 'did not find row to be updated');

SELECT * FROM spock.replay_exception('replay_t');
SELECT * FROM replay_t ORDER BY id;
SELECT count(*) AS kept_for_resolution FROM spock.exception_log
 WHERE table_name = 'replay_t';

-- An older local row is brought up to date by a change that committed after
-- the local row did (e.g. a node whose clock was recovered).
DELETE FROM spock.exception_log WHERE table_name = 'replay_t';
INSERT INTO replay_t VALUES (2, 'local-first');

INSERT INTO spock.exception_log (
    remote_origin, remote_commit_ts, command_counter, retry_errored_at,
    remote_xid, local_origin, local_commit_ts, table_schema, table_name,
    operation, local_tup, remote_old_tup, remote_new_tup,
    ddl_statement, ddl_user, error_message)
VALUES (
    :roident, '2030-01-01 00:00:00+00', 3, '2030-01-01 00:00:01+00',
    102, NULL, NULL, 'public', 'replay_t',
    'UPDATE', NULL,
    '[{"attname": "id", "atttype": "int4", "value": 2},
      {"attname": "val", "atttype": "text", "value": "local-first"}]'::jsonb,
    '[{"attname": "id", "atttype": "int4", "value": 2},
      {"attname": "val", "atttype": "text", "value": "from-remote"}]'::jsonb,
    NULL, NULL, 'did not find row to be updated');

SELECT * FROM spock.replay_exception('replay_t');
SELECT * FROM replay_t ORDER BY id;
SELECT count(*) AS log_empty FROM spock.exception_log
 WHERE table_name = 'replay_t';

-- DELETE replay through the stored replica identity.
INSERT INTO spock.exception_log (
    remote_origin, remote_commit_ts, command_counter, retry_errored_at,
    remote_xid, local_origin, local_commit_ts, table_schema, table_name,
    operation, local_tup, remote_old_tup, remote_new_tup,
    ddl_statement, ddl_user, error_message)
VALUES (
    :roident, '2030-01-01 00:00:10+00', 4, '2030-01-01 00:00:11+00',
    103, NULL, NULL, 'public', 'replay_t',
    'DELETE', NULL,
    '[{"attname": "id", "atttype": "int4", "value": 2}]'::jsonb,
    NULL, NULL, NULL, 'did not find row to be deleted');

SELECT * FROM spock.replay_exception('replay_t');
SELECT * FROM replay_t ORDER BY id;
SELECT count(*) AS log_empty FROM spock.exception_log
 WHERE table_name = 'replay_t';

-- A cancelled replay (statement timeout) must leave no session origin
-- attached: a later plain write is again attributed to this node.
BEGIN;
SET LOCAL statement_timeout = '50ms';
SELECT spock.replay_set_origin(:roident);
SELECT pg_sleep(0.5);
ROLLBACK;

INSERT INTO replay_t VALUES (3, 'after-cancel');
SELECT roident = 0 AS origin_restored_after_cancel
  FROM pg_xact_commit_timestamp_origin((SELECT xmin FROM replay_t WHERE id = 3));

-- Attaching an origin that does not exist is refused cleanly.
SELECT spock.replay_set_origin(12345678);

-- Leave no trace for the following tests.
DELETE FROM spock.exception_log WHERE table_name = 'replay_t';
DROP TABLE replay_t;
SELECT pg_replication_origin_drop('replay_test_origin');
