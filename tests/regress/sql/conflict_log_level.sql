-- spock.conflict_log_level must reject levels that abort work.
\set VERBOSITY terse

SET spock.conflict_log_level = 'error';
SET spock.conflict_log_level = 'fatal';
SET spock.conflict_log_level = 'panic';

ALTER SYSTEM SET spock.conflict_log_level = 'error';
ALTER SYSTEM SET spock.conflict_log_level = 'fatal';
ALTER SYSTEM SET spock.conflict_log_level = 'panic';

-- Levels up to warning and log are still accepted.
SET spock.conflict_log_level = 'debug5';
SET spock.conflict_log_level = 'debug4';
SET spock.conflict_log_level = 'debug3';
SET spock.conflict_log_level = 'debug2';
SET spock.conflict_log_level = 'debug1';
SET spock.conflict_log_level = 'info';
SET spock.conflict_log_level = 'notice';
SET spock.conflict_log_level = 'warning';
SET spock.conflict_log_level = 'log';
SELECT enumvals FROM pg_settings WHERE name = 'spock.conflict_log_level';
