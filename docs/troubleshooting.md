# Troubleshooting Spock

This document provides solutions to common issues encountered when using
Spock for PostgreSQL logical replication.

## Common Replication Issues

This section describes common problems that prevent replication from
working correctly and provides solutions for each issue.

### Replication Not Starting

If replication fails to start, check the following items:

- Verify `pg_hba.conf` entries allow secure connections between nodes.
- Test network connectivity between nodes with the following command:

  ```bash
  psql -h <remote_node_ip> -U postgres -d <database_name>
  ```

- You can check the PostgreSQL logs for detailed error messages with this
  command:

  ```bash
  tail -f /var/lib/pgsql/18/data/log/postgresql-*.log
  ```

- You can verify that the Spock extension is created on both nodes with this
  query:

  ```sql
  SELECT extname, extversion FROM pg_extension WHERE extname = 'spock';
  ```

### Subscription Stuck in Initializing State

If a subscription remains in the initializing state, verify the following
configuration parameters.

- Check that `max_replication_slots` is set to a sufficient value:

  ```sql
  SHOW max_replication_slots;
  ```

  The minimum value is one per node on the provider.

- Verify that `max_wal_senders` is set to a sufficient value:

  ```sql
  SHOW max_wal_senders;
  ```

  The minimum value is one per node on the provider.

- For PostgreSQL 18+, check the `max_active_replication_origins` setting:

  ```sql
  SHOW max_active_replication_origins;
  ```

  Ensure that the value to at least the number of subscriptions plus headroom.

- If parameters were modified, restart PostgreSQL with this command:

  ```bash
  sudo systemctl restart postgresql-18
  ```

- Check the subscription status with this query:

  ```sql
  SELECT * FROM spock.sub_show_status();
  ```

### DDL Not Replicating

If DDL statements are not replicating across nodes, check the following
settings.

- Verify that automatic DDL replication is enabled with this query:

  ```sql
  SHOW spock.enable_ddl_replication;
  ```

  The value should be `on`.

- Check that the `include_ddl_repset` parameter is enabled:

  ```sql
  SHOW spock.include_ddl_repset;
  ```

- Ensure that schema structures match on both nodes before enabling auto-DDL.
- To confirm that DDL is replicated from functions, verify this setting is
  enabled:

  ```sql
  SHOW spock.allow_ddl_from_functions;
  ```

!!! warning

    Some DDL statements are intentionally not replicated, such as `CREATE
    DATABASE`. The `CREATE TABLE...AS...` statement generates a warning:
    "DDL statement replicated, but could be unsafe."

### UPDATE or DELETE Operations Fail

If `UPDATE` or `DELETE` operations fail with *unable to find tuple* errors,
the table may be missing a primary key or replica identity.

To resolve this issue, choose one of the following solutions:

- Add a primary key to the table with the following command:

  ```sql
  ALTER TABLE table_name ADD PRIMARY KEY (column_name);
  ```

- Alternatively, set a replica identity using a unique index:

  ```sql
  ALTER TABLE table_name REPLICA IDENTITY USING INDEX index_name;
  ```

The unique index must be non-partial, non-deferrable, and use `NOT NULL`
columns.

!!! note

    `REPLICA IDENTITY FULL` is only supported with Delta-Apply columns on
    primary key tables.

### Unique Constraint Conflicts

If you encounter unique constraint violations during replication, ensure
only one `UNIQUE` index or constraint exists on downstream tables.

Spock skips deferrable unique indexes and constraints when it checks for
`INSERT` conflicts, so it can't detect conflicts on them. To resolve this
issue, convert deferrable constraints to non-deferrable:

```sql
ALTER TABLE table_name DROP CONSTRAINT constraint_name;
ALTER TABLE table_name ADD CONSTRAINT constraint_name UNIQUE (column_name);
```

### Delta-Apply Column Errors

Spock doesn't check for NULL values in Delta-Apply columns, so a NULL value
can produce an incorrect result or an apply error. Ensure all Delta-Apply
columns have NOT NULL constraints.

```sql
ALTER TABLE table_name ALTER COLUMN column_name SET NOT NULL;
```

Then configure the Delta-Apply column with the following command:

```sql
ALTER TABLE table_name ALTER COLUMN column_name
  SET (log_old_value=true, delta_apply_function=spock.delta_apply);
```

## Configuration Issues

This section covers problems related to PostgreSQL and Spock configuration
parameters that can cause replication issues.

### Missing Required Parameters

The following parameters are required in `postgresql.conf` for Spock to
function properly:

```sql
wal_level = logical
max_worker_processes = 10
max_replication_slots = 10
max_wal_senders = 10
shared_preload_libraries = 'spock'
track_commit_timestamp = on
```

After modifying `postgresql.conf`, restart PostgreSQL with this command:

```bash
sudo systemctl restart postgresql-18
```

### Decoding Fails on `spock_output`

Replication stops — either a new subscription never leaves the initializing
state, or an established subscription stops applying after a minor-version
upgrade — and the provider's log records:

```
ERROR:  library "spock_output" may not be used as an output plugin
HINT:   If it is safe for all REPLICATION users to use this library as an
        output plugin, add it to "output_plugin_libraries" and reload the
        server configuration.
```

A 2026 PostgreSQL security fix (CVE-2026-6471, back-patched to every supported
major) added the `output_plugin_libraries` parameter, and a library may no
longer be used as an output plugin unless it is listed there. The default,
`'pgoutput, test_decoding'`, excludes `spock_output`.

The check runs whenever logical decoding starts, not only when the slot is
created, so this is not limited to new subscriptions: a cluster that has been
replicating for months will stop the first time a walsender starts decoding
after the upgrade. Add the library on **every** node a subscription may connect
to — which, in a mesh, is all of them — keeping the core defaults:

```sql
output_plugin_libraries = 'pgoutput, test_decoding, spock_output'
```

Include physical standbys and Patroni replicas that hold synchronized failover
slots: a copied slot keeps `spock_output` as its plugin, so a standby missing
this setting serves replication only until it is promoted, and then fails.

The parameter is `PGC_SUSET`, so `SELECT pg_reload_conf();` is enough — no
restart needed. Re-enable the subscription afterwards if the failure had
already disabled it.

Only set the parameter if your server has it; on a release predating the fix,
an unrecognised parameter in `postgresql.conf` stops the server from starting.
Check with:

```sql
SELECT current_setting('output_plugin_libraries', true);
```

A NULL result means the parameter does not exist and must not be set.

### Conflict Resolution Issues

To check the conflict resolution setting, use this query:

```sql
SHOW spock.conflict_resolution;
```

In Spock 5, `last_update_wins` is the only accepted value. If replication
stops because of an error, see
[Exception Handling Behavior](#exception-handling-behavior).

!!! note

    The `last_update_wins` setting requires `track_commit_timestamp = on`;
    the server doesn't start with Spock loaded when it is off.

### Exception Handling Behavior

If replication is stopping due to errors, check the exception behavior
setting with this query:

```sql
SHOW spock.exception_behaviour;
```

The following values are available:

- `transdiscard` - Discard the entire transaction on ERROR.
- `discard` - Continue processing without the ERROR statement.
- `sub_disable` - Disable the subscription and queue transactions.

To change the setting, use the following command:

```sql
ALTER SYSTEM SET spock.exception_behaviour = 'discard';
SELECT pg_reload_conf();
```

You can check the exception log table for details with this query:

```sql
SELECT * FROM spock.exception_log ORDER BY retry_errored_at DESC LIMIT 10;
```

## Performance Issues

This section addresses performance-related problems that can affect
replication speed and efficiency.

### High Replication Lag

If replication lag is increasing, check the lag status with this query:

```sql
SELECT * FROM spock.lag_tracker;
```

The query displays `replication_lag_bytes` and `replication_lag` for each
subscription.

Possible causes and solutions include:

- Insufficient `max_worker_processes` - increase the value.
- Network bandwidth limitations - check network throughput.
- Large transactions - break into smaller transactions if possible.
- Slow subscriber hardware - upgrade hardware or reduce workload.

### Batch Insert Mode Not Activating

Batch inserts are not supported in this release.

### Feedback Frequency Issues

If you experience feedback overhead during bulk operations, adjust the
feedback frequency with the following command:

```sql
ALTER SYSTEM SET spock.feedback_frequency = 500;
SELECT pg_reload_conf();
```

The default value is 200. Higher values reduce overhead during bulk
catch-up; lower values provide more frequent feedback.

## Node Failure and Recovery

This section explains how to recover from node failures and restore
replication after a node becomes unavailable.

### Catastrophic Node Failure

If a node fails catastrophically, use ACE (Active Consistency Engine) to
recover missing data.

The recovery workflow involves five phases; see
[Recovering from Catastrophic Node Failure](recovery/catastrophic_node_failure.md)
for the full procedure:

1. Assess damage by checking subscription status on surviving nodes.

2. Identify missing data using ACE table-diff with these flags:

   ```bash
   ./ace table-diff --nodes n2,n3,n4 --against-origin n1 \
     --until 2026-02-11T14:30:00Z --output json cluster public.table_name
   ```

3. Repair affected tables using ACE table-repair:

   ```bash
   ./ace table-repair --diff-file=diff_file.json \
     --nodes n2,n3,n4 --recovery-mode --source-of-truth n3 \
     --preserve-origin cluster public.table_name
   ```

4. Validate by re-running table-diff without `--against-origin` and
   `--until` to confirm tables match.

5. On every surviving node, drop the subscriptions from the failed node and
   then the node:

   ```sql
   SELECT spock.sub_drop(subscription_name := 'sub_to_failed_node');
   SELECT spock.node_drop(node_name := 'failed_node', ifexists := true);
   ```

!!! warning

    Always use the `--preserve-origin` flag with table-repair during
    recovery to maintain replication metadata. Without this flag, repaired
    rows get wrong origin IDs and timestamps, causing conflicts.

### Subscription Down Status

If a subscription shows `down` status, check the following items:

- Verify the provider node is running and accessible.
- Check replication slots on the provider with this query:

  ```sql
  SELECT slot_name, active FROM pg_replication_slots;
  ```

- Review PostgreSQL logs on both provider and subscriber nodes.
- Restart the subscription with these commands:

  ```sql
  SELECT spock.sub_disable(subscription_name := 'sub_name');
  SELECT spock.sub_enable(subscription_name := 'sub_name');
  ```

## Upgrade Issues

This section provides guidance on verifying and troubleshooting Spock
installations after upgrading to a new version.

### Post-Upgrade Verification

After upgrading Spock, verify the installation with the following checks.

1. Check the extension version with this query:

   ```sql
   SELECT extname, extversion FROM pg_extension WHERE extname = 'spock';
   ```

2. Verify subscription status with this query:

   ```sql
   SELECT sub_name, sub_enabled FROM spock.subscription;
   ```

3. Check replication slots with this query:

   ```sql
   SELECT slot_name, active FROM pg_replication_slots;
   ```

4. Monitor replication lag with this query:

   ```sql
   SELECT application_name, state, write_lag FROM pg_stat_replication;
   ```

### DDL Replication After Upgrade

If DDL replication was disabled for the upgrade, re-enable it on all
nodes with the following commands:

```sql
SELECT spock.replicate_ddl('SET spock.enable_ddl_replication = on');
SELECT pg_reload_conf();
```

## Special Feature Issues

This section covers troubleshooting for advanced Spock features including
row filters, column filters, and partitioned tables.

### Row Filter Errors

On PostgreSQL 17 and earlier, if row filters are causing replication to
stop, check for volatile functions, such as `random()`, in the filter
expression. Volatile functions can produce different results on evaluation
and cause errors. Replace them with immutable alternatives, or remove them
from the filter.

On PostgreSQL 18 and later, `spock.repset_add_table` rejects a filter that
uses a volatile or stable function (such as `now()`), or a user-defined
function, operator, type, or collation, with the error
`invalid publication WHERE expression`. Use only immutable built-in
functions in the filter.

### Column Filter Issues

If columns are missing after filtering, note the following behaviors:

- System columns (`xmin`, `ctid`) cannot be filtered.
- Dropping a filtered column automatically removes it from the filter.
- New columns are not automatically included in existing filters.

Spock has no function that changes the column list of a table that is
already in a replication set. To include new columns, first add the columns
to the table on every node. Then remove the table from the replication set
and add it again with the new column list, in a single transaction, so that
no change to the table is decoded while it's out of the set. The column list
must include the table's replica identity (primary key) columns. Removing the
table also deletes its row filter, so if the table has one, read it first and
pass it to `spock.repset_add_table`.

In the following example, the query returns the table's current row filter,
or `NULL` if it has none:

```sql
SELECT pg_get_expr(rst.set_row_filter, rst.set_reloid) AS row_filter
FROM spock.replication_set_table rst
JOIN spock.replication_set rs USING (set_id)
WHERE rs.set_name = 'default'
  AND rst.set_reloid = 'public.table_name'::regclass;
```

If the table is partitioned, removing it also removes its partitions, and
adding it again adds every partition with the parent's column list and row
filter. A partition's own row filter is replaced, and a partition that was
left out of the replication set is added again. Before you run the
transaction, list the partitions' entries in `spock.replication_set_table`
(`pg_inherits` lists the table's partitions); then, in the same transaction,
use `spock.repset_remove_partition()` and `spock.repset_add_partition()` to
restore them. Those two functions take no replication set argument; they act
on every replication set that contains the parent table, so they can't restore
a partition that has a different row filter in each of those sets. If the
parent is in more than one set, check each set's partition entries after the
transaction.

In the following example, the transaction removes the table and adds it
again with the new column list and the row filter that the query returned;
leave out `row_filter` if the query returned `NULL`:

```sql
BEGIN;
SELECT spock.repset_remove_table(
    set_name := 'default',
    relation := 'public.table_name'
);
SELECT spock.repset_add_table(
    set_name := 'default',
    relation := 'public.table_name',
    columns := ARRAY['id', 'col1', 'col2', 'new_col'],
    row_filter := 'col1 > 0'
);
COMMIT;
```

Adding the table again doesn't copy the existing values of the new column
to the subscribers; only changes made afterward include them. To copy the
existing values, resynchronize the table on each subscriber with
[`spock.sub_resync_table()`](spock_functions/functions/spock_sub_resync_table.md).
Resynchronizing truncates the subscriber's copy of the table, and every
table that references it with a foreign key, before copying the data again.
The referencing tables aren't copied again; resynchronize them too, or back
up their rows first. Resynchronizing also replaces data that exists only on
the subscriber; rows that aren't on the provider are deleted, and columns
that aren't in the column list lose their values.

### Partitioned Table Replication

If new partitions are not replicating, add them manually with the
following command:

```sql
SELECT spock.repset_add_partition(
    set_name := 'default',
    relation := 'public.parent_table',
    partition_name := 'public.new_partition'
);
```

The parent table is synced during initial sync, but new partitions
created after sync must be added explicitly.


## Checking Logs

PostgreSQL logs provide detailed information about replication errors and
issues.

Locate log files with this query:

```sql
SHOW log_directory;
SHOW log_filename;
```

On RHEL/Rocky Linux, logs are typically located at:

```
/var/lib/pgsql/18/data/log/
```

Monitor logs in real-time with this command:

```bash
tail -f /var/lib/pgsql/18/data/log/postgresql-*.log
```

Filter for Spock-related messages with this command:

```bash
grep -i spock /var/lib/pgsql/18/data/log/postgresql-*.log
```

## Getting Help

If you cannot resolve your issue using this troubleshooting guide, gather
the following information before requesting support:

- Spock version from `SELECT extversion FROM pg_extension WHERE extname = 'spock';`
- PostgreSQL version from `SELECT version();`
- Operating system and version
- Configuration settings from `postgresql.conf`
- Relevant error messages from PostgreSQL logs
- Subscription status from `SELECT * FROM spock.sub_show_status();`
- Node status from `SELECT * FROM spock.node;`
- Replication lag from `SELECT * FROM spock.lag_tracker;`

For more information, see the following resources:

- The [Spock Functions Reference](spock_functions/index.md) document
  provides detailed function documentation.
- The [Configuring Spock](configuring.md) document describes configuration
  parameters and settings.
- The [Limitations and Restrictions](limitations.md) document explains
  known limitations and constraints that may affect your replication setup.
- The [FAQ](FAQ.md) document answers frequently asked questions.
