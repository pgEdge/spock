# Using Spock in Read-Only Mode

Spock can run a node in read-only mode, which the `spock.readonly` setting
controls. In Spock 5, read-only mode applies to every role, including
superusers.

## Choosing a Read-Only Setting

The following table describes the values of `spock.readonly`:

| Value  | Description |
|--------|-------------|
| `off`  | No restrictions. This is the default. |
| `user` | Blocks writes from every SQL session, including superuser sessions. Spock's apply workers continue to apply replicated row changes, but reject replicated DDL. |
| `all`  | Blocks writes from every SQL session, and also stops the apply workers, so the node stops applying inbound replication. |

In read-only mode, Spock allows only the following statements:

- `SELECT` statements.
- `COPY ... TO` statements.
- `EXPLAIN`, `SET`, and `SHOW` statements.
- `PREPARE`, `EXECUTE`, and `DEALLOCATE` statements.
- transaction control statements, such as `BEGIN` and `COMMIT`.
- `ALTER SYSTEM` statements.

Spock rejects every other statement, including DML, DDL, `TRUNCATE`,
`GRANT`, and `REVOKE`, with the error
`spock: invalid statement for a read-only cluster`. Spock also refuses to
resynchronize a table with `spock.sub_resync_table` while `spock.readonly`
is `user` or `all`.

!!! warning

    In `user` mode, the apply workers reject replicated DDL with the same
    error. With the default `spock.exception_behaviour` (`transdiscard`),
    Spock records the failure in `spock.exception_log` and discards the
    whole transaction that carried the DDL; with `discard` it skips only the
    DDL statement, and with `sub_disable` it disables the subscription
    instead. Under `transdiscard` and `discard`, Spock does not reapply the
    discarded DDL after you turn read-only mode off, so the node's schema no
    longer matches the other nodes. Later replicated rows that depend on the
    missing DDL also fail on this node; Spock records them in
    `spock.exception_log` and discards them. Under `sub_disable`, Spock
    applies the whole transaction, including the DDL, when you turn
    read-only mode off and re-enable the subscription, so the schema stays
    in step. Use `all` mode instead when other nodes might replicate DDL; in
    `all` mode, Spock queues inbound changes, including DDL, and applies
    them when read-only mode ends.

!!! note

    Read-only mode applies to SQL statements only. The PostgreSQL core does
    not know about read-only mode, so some functions (such as calls to the
    `lo_open()` C function), the checkpointer, the background writer, the WAL
    writer, and the autovacuum launcher keep running. Some files are not
    read-only, and in some cases PostgreSQL still writes to disk.

## Setting Read-Only Mode

Only a superuser can change `spock.readonly`, and the change takes effect
without a restart. To set read-only mode for the node, use `ALTER SYSTEM`
and reload the configuration:

```sql
ALTER SYSTEM SET spock.readonly = 'user';
SELECT pg_reload_conf();
```

To return the node to normal operation, use the following commands:

```sql
ALTER SYSTEM SET spock.readonly = 'off';
SELECT pg_reload_conf();
```

Spock allows `ALTER SYSTEM` in read-only mode, so a superuser can always
turn read-only mode off. A superuser can also turn it off for a single
session, for example to make a repair, with `SET spock.readonly = off;`.

To display the current setting, use the `SHOW` command:

```sql
SHOW spock.readonly;
```

The command returns `off`, `user`, or `all`.
