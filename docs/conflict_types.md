## Conflict Types

For conflict *avoidance* using delta-apply columns, see
[Conflict Avoidance and Delta-Apply Columns](conflicts.md).

In a multi-master replication environment, conflicts occur when two or
more nodes make changes to the same row (as identified by a primary key
or replica identity) at overlapping times. Spock detects these conflicts
during the apply phase on the subscribing node and resolves them
according to a configurable resolution strategy.

Each conflict is classified as one of the types described below.
Resolvable conflicts are recorded in the `spock.resolutions` table
(when `spock.save_resolutions` is enabled); non-resolvable conflicts
are recorded in `spock.exception_log`.

### Summary Table

| Conflict Type              | DML       | Resolvable                          |
|----------------------------|-----------|-------------------------------------|
| `insert_exists`            | INSERT    | Yes                                 |
| `update_origin_differs`    | UPDATE    | N/A (normal flow, not recorded)     |
| `update_exists`            | UPDATE    | No (unique constraint violated), saved in `spock.exception_log` |
| `update_missing`           | UPDATE    | No (row not found), saved in `spock.exception_log`              |
| `delete_origin_differs`    | DELETE    | N/A (normal flow, not recorded)     |
| `delete_missing`           | DELETE    | Yes                                 |
| `delete_exists`            | DELETE    | Yes                                 |

A conflict is **resolvable** when Spock can automatically choose a
winning tuple and continue replication without operator intervention.
`update_missing` and `update_exists` are not resolvable and result in
an ERROR that is recorded in `spock.exception_log`.

---

### `insert_exists`

A remote INSERT arrives but a row with the same primary key (or replica
identity) already exists on the local node. This typically happens when
two nodes independently insert a row with the same key.

Spock detects the conflict by looking up the incoming tuple against
unique indexes (primary key, replica identity, and optionally all
unique constraints when `spock.check_all_uc_indexes` is enabled).

**Resolution:** The configurable conflict resolver (default
`last_update_wins`) compares the commit timestamps of the local and
remote rows. The winner's values are applied as an UPDATE to the
existing row.

---

### `update_origin_differs`

A remote UPDATE targets a row whose local copy was last modified by a
different replication origin. In a multi-master topology this is the
normal flow of replication -- two nodes each modify a row and the
changes propagate -- so Spock does not treat it as a true conflict.
PostgreSQL's native logical replication does classify it as a conflict,
however, so Spock tracks the type for completeness and supports
optional logging via the `spock.log_origin_change` GUC.

Spock detects this by comparing `replorigin_session_origin` (the
source of the incoming change) with the origin recorded on the local
tuple. Changes from the same origin or the same local transaction are
silently applied without any conflict reporting.

**Resolution:** The configurable conflict resolver (default
`last_update_wins`) determines the winner. Since this is normal
replication flow, the event is not written to `spock.resolutions`
regardless of which side wins.

---

### `update_exists`

A remote UPDATE is applied successfully via the replica identity, but
the new row values violate a unique constraint on a different index.
For example, the UPDATE changes a column that is part of a secondary
unique index and the new value collides with another existing row.

This conflict type matches the definition used by PostgreSQL 18's
native logical replication. Spock reports it to the PostgreSQL server
log and PG18 conflict statistics when the unique constraint violation
is detected.

**Resolution:** This conflict is **not** automatically resolvable. The
error is written to `spock.exception_log`.

---

### `update_missing`

A remote UPDATE cannot find the target row on the local node. The row
may have been deleted locally, or it may never have arrived due to a
replication gap.

Spock retries the lookup several times (with short waits) in case the
row is being inserted by a concurrent transaction. If the row still
cannot be found after retries, the conflict is raised.

**Resolution:** This conflict is **not resolvable**. Spock raises an
ERROR, which is logged to `spock.exception_log`.

---

### `delete_origin_differs`

A remote DELETE targets a row that exists locally but was last modified
by a different replication origin. As with `update_origin_differs`,
this is normal replication flow rather than a true conflict -- one node
deletes a row while another node's earlier update is still in flight.
Spock tracks the type because PostgreSQL's native logical replication
considers it a conflict, and supports optional logging via
`spock.log_origin_change`.

If the local tuple came from the same origin as the incoming delete,
or from the same local transaction, the delete is applied silently
with no conflict reporting.

**Resolution:** The configurable conflict resolver (default
`last_update_wins`) determines the winner. When the remote DELETE
wins, the delete proceeds. When the local tuple wins (it is newer),
the delete is skipped and the row is preserved; this case is reported
as `delete_exists` instead.

---

### `delete_missing`

A remote DELETE cannot find the target row on the local node. The row
was likely already deleted by a local or other replicated transaction.

As with `update_missing`, Spock retries the lookup several times
before confirming the row is absent.

**Resolution:** The conflict is automatically resolved by skipping the
delete (`skip`). Since the row is already gone, the desired end state
has been achieved. If `spock.save_resolutions` is enabled, Spock records
the event in the `spock.resolutions` table.

---

### `delete_exists`

A remote DELETE arrives but the local copy of the row has a more
recent commit timestamp than the delete. This is unique to Spock and
does not have a counterpart in native PostgreSQL logical replication.

This occurs when one node deletes a row while another node updates it
with a later timestamp. The delete is the older operation, so the
updated row should be preserved.

**Resolution:** The delete is skipped and the local (newer) row is
kept (`skip` / `keep_local`). If `spock.save_resolutions` is enabled,
Spock records the event in the `spock.resolutions` table.

---

### Conflict Resolution Strategies

The `spock.conflict_resolution` GUC controls how resolvable conflicts
(all types except `update_missing` and `update_exists`) are decided. In
current Spock releases the only supported value is:

| Strategy              | Behavior                                                  |
|-----------------------|-----------------------------------------------------------|
| `last_update_wins`    | The row with the most recent commit timestamp wins (default). |

`last_update_wins` requires `track_commit_timestamp = on` in
`postgresql.conf`.

**Tiebreaker:** When two rows have identical commit timestamps, Spock
uses the `tiebreaker` value from the `spock.node` configuration to
determine a winner. The node with the lower tiebreaker value wins. By
default the tiebreaker is set to the node's unique ID.

**Tiebreaker resolution is always local.** Every node keeps its own copy
of what it believes each node's tiebreaker to be, read from its *own*
`spock.node.info` column. A node's `info` (including `tiebreaker`) is
populated once -- either when the node is created, or when another node
first subscribes to it (via `spock.sub_create()`, which fetches the
provider's node metadata at that moment).

A node's own `location`, `country`, and `info` (including `tiebreaker`)
can be changed afterward with
[`spock.node_alter`](spock_functions/functions/spock_node_alter.md) --
the recommended way, since it validates a `tiebreaker` value and merges
`info` rather than replacing it -- or with a raw `UPDATE spock.node`.
Either way, the change propagates **automatically to every node that
subscribes to it *directly*** (see
[Automatic Node Metadata Propagation](spock_functions/node_mgmt.md#automatic-node-metadata-propagation)):

```sql
-- on n1, one of these two (node_alter validates tiebreaker, UPDATE does not):
SELECT spock.node_alter(p_info_patch => '{"tiebreaker": <unique_integer>}'::jsonb);

UPDATE spock.node
   SET info = COALESCE(info, '{}'::jsonb) ||
              '{"tiebreaker": <unique_integer>}'
 WHERE node_id = (SELECT node_id FROM spock.node_info());
```

Every node that subscribes to `n1` directly picks this up with no
further action. The message is not forwarded through a cascade topology
(Node A → Node B → Node C): Node C normally has no `spock.node` row for
`n1` unless it subscribes to `n1`, so there is nothing for it to update.

A node that has a row for `n1` but did not apply the message keeps the old
value. This happens when the transaction carrying the message is skipped or
discarded by the exception handling. Use
[`spock.node_refresh_info`](spock_functions/functions/spock_node_refresh_info.md)
to catch up on demand:

```sql
-- on a node that has a stale row for n1:
SELECT spock.node_refresh_info('n1');   -- one node

SELECT spock.node_refresh_info();       -- or every known peer at once
```

Leaving some nodes unrefreshed has the same effect as updating them with
different values: the cluster ends up with disagreeing tiebreaker values
for the same node, which can cause different nodes to resolve the
identical conflict differently.

### Frozen Tuples and Missing Timestamp Data

Timestamp-based conflict resolution depends on commit timestamp and
origin information being available for the local tuple.

**Rows without commit timestamp data.** Freezing keeps a row's original
transaction ID, so Spock still reads the commit timestamp of a frozen row. The
timestamp is lost in the following cases:

- PostgreSQL truncates old commit timestamp data.
- The row was committed while `track_commit_timestamp` was off.
- The row was written before a major-version upgrade with `pg_upgrade`, which
  doesn't copy commit timestamp data.
- PostgreSQL started with `track_commit_timestamp` off after the row was
  written, which removes the recorded data.

For such a row, Spock treats the local timestamp as zero, so the remote change
always wins. The missing timestamp doesn't produce a conflict of its own for an
UPDATE or DELETE, although other conflicts, such as `update_exists`, are still
reported; an INSERT is still reported as `insert_exists` with an empty local
timestamp, and recorded in `spock.resolutions` when `spock.save_resolutions` is
on.

**`track_commit_timestamp` is required.** Spock rejects
`last_update_wins`, the only `spock.conflict_resolution` value, when
`track_commit_timestamp` is off, so a server with Spock loaded doesn't start
unless commit timestamps are on.

### Conflict Logging

- **`spock.save_resolutions`** (default `off`) -- When enabled,
  resolved conflicts are written to the `spock.resolutions` table
  with full tuple details in JSON format.
- **`spock.conflict_log_level`** (default `LOG`) -- Controls the
  PostgreSQL log level at which detected conflicts are reported. Accepted
  values are `DEBUG5` through `WARNING` and `LOG`; `ERROR`, `FATAL` and
  `PANIC` are rejected. Set to a level below `log_min_messages` to suppress
  log output.
- **`spock.log_origin_change`** (default `none`) -- Controls whether
  `update_origin_differs` and `delete_origin_differs` events (normal
  replication flow) are logged to the PostgreSQL server log. These
  events are never written to `spock.resolutions`. Options: `none`,
  `remote_only_differs`, `since_sub_creation`.

### Comparison with PostgreSQL 18 Native Logical Replication

PostgreSQL 18 introduced built-in conflict detection for logical
replication. Spock's conflict types are aligned with PostgreSQL's
definitions (same names, same enum ordering) so that the two systems
report conflicts in a consistent way. The key differences are in how
each system *resolves* conflicts and where it *records* them.

| Conflict Type           | PostgreSQL 18                          | Spock (with last update wins)                |
|-------------------------|----------------------------------------|----------------------------------------------|
| `insert_exists`         | Logs and raises ERROR.                 | Resolves via `last_update_wins`; transforms INSERT into UPDATE of the winning tuple. |
| `update_origin_differs` | Logs and always applies the remote tuple. | Resolves via `last_update_wins`; local tuple can win. Treated as normal replication flow (not a true conflict) with optional logging via `log_origin_change`. |
| `update_exists`         | Detects unique constraint violation on updated row; logs. | Logs and records in `spock.exception_log`. |
| `update_missing`        | Logs and skips.                        | Logs and records in `spock.exception_log`. |
| `delete_origin_differs` | Logs and always applies the delete.    | Resolves via `last_update_wins`; local tuple can win (reported as `delete_exists`). Treated as normal replication flow (not a true conflict) with optional logging. |
| `delete_missing`        | Logs and skips.                        | Logs and skips. Records in `spock.resolutions` when `spock.save_resolutions` is enabled. |
| `delete_exists`         | No equivalent.                         | Unique to Spock. The local row is newer than the remote DELETE, so the delete is skipped and the row is preserved. |

**Resolution.** PostgreSQL 18 does not resolve conflicts -- it either
applies the remote change unconditionally or skips the operation, and
logs the event. Spock adds configurable resolution strategies (default
`last_update_wins`) with a tiebreaker mechanism, allowing the local
tuple to win when it is more recent.

**Persistence.** PostgreSQL 18 writes conflicts only to the PostgreSQL server
log. When `spock.save_resolutions` is enabled, Spock also persists
`insert_exists`, `delete_missing`, and `delete_exists` conflicts in the
`spock.resolutions` table, with full tuple details in JSON. Independently of
that setting, Spock records non-resolvable conflicts (`update_missing` and
`update_exists`) in `spock.exception_log` unless `spock.exception_logging` is
`none`. Origin-differs events are not persisted to either table.

**Statistics.** On PostgreSQL 18, Spock reports all conflict types to
the native `pgstat` subscription conflict statistics, so they appear
in the same views used by built-in logical replication.
