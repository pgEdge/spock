## NAME

spock.replay_exception()

### SYNOPSIS

spock.replay_exception ( table_name text, dry_run boolean DEFAULT false )
RETURNS TABLE (
    remote_commit_ts timestamptz,
    command_counter  integer,
    operation        text,
    status           text,
    detail           text
)

### RETURNS

One row per `spock.exception_log` entry for the table, in commit order:

  - `remote_commit_ts`, `command_counter`, `operation` identify the logged
    change.
  - `status` is `applied`, `skipped` (dry run or DDL), `skipped-local-newer`
    or `failed`.
  - `detail` explains a skip or a failure.

### DESCRIPTION

Re-applies the row changes stored in `spock.exception_log` for one table,
in commit order.  This recovers rows lost before the change that caused the
apply error was fixed:

  - `INSERT` is replayed as an upsert on the target's primary key
    (idempotent; a row that already arrived is updated in place, not
    duplicated).
  - `UPDATE` is replayed as an upsert.  The "did not find row to be
    updated" exceptions store only the new row (`remote_old_tup` is empty),
    so the row is located through its primary key.
  - `DELETE` is replayed using the replica-identity columns stored in
    `remote_old_tup`.

A change is applied only if it is still the newest known version of the
row: when `track_commit_timestamp` is on and the local row committed after
the stored change, the replay is reported as `skipped-local-newer` and the
local row is left untouched.

If the target is a compressed TimescaleDB chunk it is decompressed first.
Writes are stamped with the exception's `remote_origin` via
`spock.replay_set_origin()`, so they are not echoed back to the node they
came from, and `pg_xact_commit_timestamp_origin()` attributes the replayed
row to the remote change.  The origin stays attached through the commit and
the session's previous origin is restored afterwards (also on timeout or
cancel).

Applied rows are removed from `spock.exception_log`; skipped and failed
rows are kept for manual resolution.  DDL exceptions are never replayed.
One call replays one table's rows: a discarded multi-table transaction is
recovered table by table, not atomically.

### ARGUMENTS

table_name

    The table whose logged exceptions should be replayed, as `schema.table`
    or a bare relation name (public is preferred when the name is
    ambiguous).  The same name the exception was logged under.

dry_run

    When true, report what would be replayed without changing anything.

### EXAMPLE

    -- See what would be replayed
    SELECT * FROM spock.replay_exception('public.payments', true);

    -- Re-apply the logged changes
    SELECT * FROM spock.replay_exception('public.payments');
