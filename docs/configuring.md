# Configuring Spock

Add the following `postgresql.conf` settings on each node in your Spock
replication scenario before creating the Spock extension. The settings enable
logical replication, load the Spock extension, and turn on commit timestamps,
which Spock requires to resolve conflicts:

```ini
wal_level = 'logical'
max_worker_processes = 10   # one per database needed on provider node
                            # one per node needed on subscriber node
max_replication_slots = 10  # one per node needed on provider node
max_wal_senders = 10        # one per node needed on provider node
shared_preload_libraries = 'spock'
track_commit_timestamp = on
output_plugin_libraries = 'pgoutput, test_decoding, spock_output'
                            # only on servers that have this parameter; see below
```

!!! warning "`output_plugin_libraries`"

    A 2026 PostgreSQL security fix (CVE-2026-6471, back-patched to every
    supported major) added the `output_plugin_libraries` parameter, and a
    library may no longer be used as an output plugin unless it is listed
    there. Its default, `'pgoutput, test_decoding'`, does not include
    `spock_output`, so on such a server logical decoding fails with:

    ```
    ERROR:  library "spock_output" may not be used as an output plugin
    ```

    The check runs every time decoding starts, not only when the slot is
    created, so an established cluster stops replicating after a minor-version
    upgrade too. Add `spock_output` to the list, keeping the core defaults, as
    shown above, on every node — including standbys, which need it once
    promoted.

    Only set the parameter if your server has it. On a PostgreSQL release
    predating the fix an unrecognised parameter in `postgresql.conf` stops the
    server from starting at all. To check, run against a server that is up:

    ```sql
    SELECT current_setting('output_plugin_libraries', true);
    ```

    A NULL result means the parameter does not exist and must not be set. You
    can also ask the binary, with no server running:

    ```bash
    postgres --describe-config | grep '^output_plugin_libraries'
    ```

After modifying the parameters and restarting the Postgres server with your
OS-specific restart command, connect with psql and create the Spock
extension:

```sql
[pg18]$ sudo -u postgres psql -U postgres -p 5432
psql (18.1)
Type "help" for help.

postgres=# CREATE EXTENSION spock;
CREATE EXTENSION
```

You will also need to modify your
[`pg_hba.conf` file](https://www.postgresql.org/docs/18/auth-pg-hba-conf.html)
to allow logical replication connections from localhost and between nodes.
Logical replication connections are treated by `pg_hba.conf` as regular
connections to the provider database.

After modifying the pg_hba.conf file on each node, restart the server to
apply the changes.


## Advanced Configuration Options for Spock

You can use the following configuration parameters (GUCs) on the psql
command line with a `SET` statement or in a Postgres configuration file
(for example, `postgresql.conf`) to configure a Spock installation.

### `spock.allow_ddl_from_functions`

`spock.allow_ddl_from_functions` enables spock to automatically replicate
DDL statements that are called within functions to also be automatically
replicated. This can be turned `off` if these functions are expected to run
on every node. When this is set to `off`, statements replicated from
functions adhere to the same rule previously described for
`include_ddl_repset`. If a table possesses a defined primary key, it will be
added into the `default` replication set; alternatively, they will be added
to the `default_insert_only` replication set.

### `spock.batch_inserts`

`spock.batch_inserts` tells Spock to use PostgreSQL's batch insert mode
when possible. The default is `on`. Spock 5 accepts this parameter, but it
has no effect; Spock 6 removes this parameter. For more information, see
[Batch Insert Mode](limitations.md#batch-insert-mode).

### `spock.channel_counters`

`spock.channel_counters` is a boolean value (the default is `true`) that
enables or disables the Spock channel statistic information collection.
Each process reads this setting when it starts and can't change it
afterward. Spock's apply workers and walsenders record the counters, so after
you change the setting and reload the configuration, the change takes effect
when those processes restart; for example, when you disable and enable the
subscription, or restart the server.

### `spock.check_all_uc_indexes`

!!! info

    This feature is experimental and `OFF` by default. Use this feature at
    your own risk.

This parameter enhances conflict resolution during `INSERT` operations in
scenarios where a row exists that meets unique constraints defined on the
table (rather than primary keys or replication identity).

If this GUC is `enabled`, Spock will continue to check unique constraint
indexes, after checking the primary key or replica identity index. Only one
conflict will be resolved, using Last-Write-Wins logic. This includes the
primary key or replica identity index. If a second conflict occurs, an
exception is recorded in the `spock.exception_log` table.

Partial unique constraints are supported, but nullable unique constraints
are not. Deferrable constraints are not supported, are filtered out and are
not checked, and therefore may still cause an exception during the final
commit.

Unique constraint indexes are checked in OID order, after the primary key.
It is therefore possible for the resolution of a unique constraint to change
the primary key value.

Child tables / foreign keys are not checked or handled. Therefore, if
resolving a unique constraint changes the primary key value, you can
inadvertently create orphaned foreign key records.

### `spock.conflict_resolution`

`spock.conflict_resolution` sets how Spock resolves conflicts between local
data and incoming changes. In Spock 5, the only accepted value, and the
default, is `last_update_wins`: Spock keeps the version of the row with the
newest commit timestamp, whether that's the local or the remote version.

`last_update_wins` requires `track_commit_timestamp = on`. If
`track_commit_timestamp` is off, a server with Spock in
`shared_preload_libraries` doesn't start, and the log shows
`FATAL: failed to initialize spock.conflict_resolution to 3` with
`DETAIL: track_commit_timestamp is off`.

### `spock.deny_all_ddl`

`spock.deny_all_ddl` is a boolean value (the default is `false`) that
enables or disables the execution of DDL statements within a Spock
configured cluster. This option can be set at postmaster startup, with the
SIGHUP mechanism, or on the command line with SQL if you're a superuser.

### `spock.enable_ddl_replication`

`spock.enable_ddl_replication` enables
[automatic replication](managing/spock_autoddl.md) of ddl statements through
the `default` replication set.

### <a name="spock-exception_behaviour"></a>`spock.exception_behaviour`

Use this GUC to specify the commit behavior of Postgres when it encounters
an ERROR within a transaction:

- `transdiscard` (the default) - set `spock.exception_behaviour` to
  `transdiscard` to instruct the server to discard a transaction if any
  operation within that transaction returns an `ERROR`.
- `discard` - set `spock.exception_behaviour` to `discard` to continue
  processing (and replicating) without interrupting server use; the server
  will commit any operation (any portion of a transaction) that does not
  return an `ERROR` statement.
- `sub_disable` - set `spock.exception_behaviour` to `sub_disable` to
  disable the subscription for the node on which the exception was
  reported; transactions for the disabled node will be added to a queue
  that is written to the WAL log file; when the subscription is enabled,
  replication will resume with the transaction that caused the exception,
  followed by the other queued transactions; you can use the
  `spock.sub_alter_skiplsn` function to skip the transaction that caused
  the exception and resume processing with the next transaction in the
  queue.

Note that the value you choose for `spock.exception_behaviour` could
potentially result in a large WAL log if transactions are allowed to
accumulate.

### `spock.exception_logging`

Use this GUC to specify which operations or transactions are written to the
exception log table:

- `all` (the default) - set `spock.exception_logging` to `all` to instruct
  the server to record all transactions that contain one or more failed
  operations in the `spock.exception_log` table; note that this setting
  will log all operations that are part of a transaction if one operation
  fails.
- `discard` - add a row to the `spock.exception_log` table for any
  discarded operation; successful transactions are not logged.
- `none` - instructs the server to not log any operation or transactions to
  the exception log table.

### `spock.exception_replay_queue_size` - DEPRECATED

This parameter will not be supported after version 5.X.

When Spock encounters a replication exception, it attempts to resolve the
exception by entering exception-handling mode, based on the value of
`spock.exception_behaviour`. Spock then writes any transaction up to a
default size of `4MB` to memory, and the apply worker replays the
transaction from memory. This provides a massive speed and performance
increase in the handling of the vast majority of exceptions. The memory
size is configurable with `spock.exception_replay_queue_size`.

Now, Spock performs as specified by the
[`spock.exception_behaviour`](#spock-exception_behaviour) parameter.

### `spock.extra_connection_options`

You can use the `spock.extra_connection_options` parameter in the
`postgresql.conf` file to assign connection options that apply to all
connections made by Spock. This can be a useful place to set up custom
keepalive options, etc.

`spock` defaults to enabling TCP keepalives to ensure that it notices when
the upstream server disappears unexpectedly. To disable them add
`keepalives = 0` to `spock.extra_connection_options`.

#### `spock.feedback_frequency`

Controls how many WAL messages the apply worker processes before sending
an LSN feedback packet to the provider. Lower values increase feedback
overhead due to synchronous socket flushes; higher values reduce overhead
during bulk catch-up. There is a time-based guard (wal_sender_timeout
divided by 2) that ensures connection liveness regardless of this setting.
The default is 200.

### Logical Slot Failover (HA Standby)

Spock creates logical replication slots on each provider node. For high
availability with a physical standby, these slots must be synchronized to the
standby so that replication can resume without data loss after a failover.

See [Logical Slot Failover](logical_slot_failover.md) for full setup
instructions, including a mandatory runbook step for clearing
`synchronized_standby_slots` on the promoted node after a failover.

#### `spock.use_native_failover_slots`

On Spock 5, PostgreSQL's native slot-failover path (PG17+) is **opt-in**,
controlled by the boolean GUC `spock.use_native_failover_slots` (default
`off`). This GUC is `PGC_POSTMASTER`, so changing it requires a **server
restart** — it cannot be set with `SET` or reloaded with `SIGHUP`.

The flag is read on the **subscriber** — the node that creates the logical
replication slot on the provider via `CREATE_REPLICATION_SLOT`. Set it on
that node, not on the provider.

ZODAN's `add_node` path differs: it checks the GUC via `dblink` on the
node that **hosts** the slot (the existing provider), not on the node
being added. Since this is a `PGC_POSTMASTER` GUC, set
`spock.use_native_failover_slots` **uniformly** on every node so both
paths behave consistently.

```ini
spock.use_native_failover_slots = on   # default: off
```

The behaviour depends on both the PostgreSQL version and this GUC:

| PostgreSQL | GUC | Slot sync mechanism | Spock worker |
|---|---|---|---|
| 15, 16 | off or on | Spock built-in `spock_failover_slots` worker | Always runs |
| 17 | off (default) | Spock built-in worker only | Always runs; no `FAILOVER` flag |
| 17 | on | Spock worker OR native `sync_replication_slots` | Yields to native if `sync_replication_slots = on` |
| 18+ | off (default) | Spock built-in `spock_failover_slots` worker | Always runs; no `FAILOVER` flag |
| 18+ | on | Native `sync_replication_slots` (required) | Not registered |

With the GUC left at its default `off`, Spock behaves exactly as it always
has on every PostgreSQL version: no slot carries the `FAILOVER` flag and the
Spock worker (below) handles synchronization.

#### PostgreSQL 17 and Later (Native Slot Sync, requires `spock.use_native_failover_slots = on`)

On PostgreSQL 17+, when `spock.use_native_failover_slots = on`, Spock marks
every logical slot with the `FAILOVER` flag at creation time. PostgreSQL's
built-in slotsync worker then synchronizes those slots automatically.

On **PostgreSQL 17**, Spock's worker only yields to native slotsync when you
also set `sync_replication_slots = on` (below). On **PostgreSQL 18+** with the
GUC on, Spock's own failover worker is not registered, so the native mechanism
is required. Either way you must configure PostgreSQL's own slot
synchronization. The `spock.use_native_failover_slots` GUC alone is not enough.

First create the physical replication slot on the primary. The standby streams
through it, and its `catalog_xmin` (fed back via `hot_standby_feedback`) is what
protects the synchronized logical slots from being invalidated:

```sql
SELECT pg_create_physical_replication_slot('physical_slot_name');
```

**Primary (`postgresql.conf`):**
```ini
# Hold logical walsenders back until the standby has confirmed the changes.
synchronized_standby_slots = 'physical_slot_name'
```

**Standby (`postgresql.conf`):**
```ini
sync_replication_slots = on                      # enable the native slotsync worker
hot_standby_feedback   = on                      # required; pins the primary's catalog vacuum
primary_slot_name      = 'physical_slot_name'    # the physical slot created above
primary_conninfo       = 'host=<primary_host> dbname=<dbname> ...'   # must include dbname
```

Only logical slots created with `failover = true` are synchronized. Spock sets
that flag automatically at slot creation when `spock.use_native_failover_slots
= on`; slots that already existed before the GUC was turned on must be
recreated to gain it.

After a failover, subscribers only need to update their `host=` in the
connection string — replication resumes from the last synchronized LSN with
no data loss. **However**, if `synchronized_standby_slots` was configured on
the primary, you must clear or update it on the newly promoted node first —
otherwise the promoted node's walsenders wait forever on the now-orphaned
physical slot(s) and logical replication to subscribers freezes. See the
[runbook in Logical Slot Failover](logical_slot_failover.md#runbook-clear-synchronized_standby_slots-after-promotion)
for the exact steps.

If the GUC is left `off` (the default), PG18+ behaves like PG15/16/17 below
— Spock's own worker is registered and runs.

#### PostgreSQL 15, 16, and 17 (Spock Built-in Worker)

On PostgreSQL 15 and 16, Spock's `spock_failover_slots` background worker
always handles slot synchronization, regardless of the GUC above (there is
no native mechanism to defer to). On PostgreSQL 17, it also handles
synchronization unless `spock.use_native_failover_slots = on` **and**
`sync_replication_slots = on` are both set, in which case it yields to the
native slotsync worker. Configure the Spock worker with the GUCs below.

### `spock.synchronize_slot_names`

List of slot name patterns to synchronize from primary to physical standby.
Accepts name prefixes (`name:foo`) or LIKE patterns (`name_like:spock%`).
Default: `name_like:%%` (synchronize all logical slots).

```ini
spock.synchronize_slot_names = 'name_like:%%'
```

Used whenever the Spock worker is running: PostgreSQL 15 and 16 always;
PostgreSQL 17 when native slotsync is not active (either
`spock.use_native_failover_slots` is `off`, or it is `on` but
`sync_replication_slots` is not enabled). On PostgreSQL 17 with native
slotsync active, or on PostgreSQL 18+ with `spock.use_native_failover_slots
= on`, this setting is ignored.

### `spock.drop_extra_slots`

When `on` (the default), the `spock_failover_slots` worker drops any slots
on the standby that do not match `spock.synchronize_slot_names`.

```ini
spock.drop_extra_slots = on
```

### `spock.primary_dsn`

Connection string used by the `spock_failover_slots` worker to connect to
the primary and read slot state. If empty, `primary_conninfo` from
`postgresql.conf` is used.

```ini
spock.primary_dsn = ''
```

### `spock.pg_standby_slot_names`

Comma-separated list of physical replication slot names that must confirm
durable flush of a given LSN before the walsender is allowed to replicate
logical changes beyond that LSN. This prevents a physical standby from
falling behind a logical subscriber.

```ini
spock.pg_standby_slot_names = 'physical_slot_1,physical_slot_2'
```

Available on every supported PostgreSQL version, and installed whenever the
Spock worker and its walsender hook are (that is, unless
`spock.use_native_failover_slots` is on). PostgreSQL's own
`synchronized_standby_slots` has no equivalent of
`spock.standby_slots_min_confirmed`: it waits for every slot it names, so
with it one standby that is down stops logical replication to every
subscriber. Use only one of them; setting both is redundant. For a failover slot
`synchronized_standby_slots` is applied first and waits for all of its
slots, so when it names every slot listed here this setting adds nothing,
and the walsender logs that; a slot listed only here still counts. A listed
slot that does not exist can never confirm: with the default `-1` the
walsender waits until `wal_sender_timeout`, logs a warning naming the slot,
and starts over, so after a promotion either create the slots on the new
primary or clear the setting there.

### `spock.standby_slots_min_confirmed`

Number of slots from `spock.pg_standby_slot_names` that must confirm a
given LSN before logical replication is allowed to proceed. The default
`-1` requires all listed slots to confirm. `0` disables the check.

```ini
spock.standby_slots_min_confirmed = -1
```

With a value lower than the number of listed slots, subscribers can receive
changes that some standbys do not have yet. After a failure, promote the
standby with the highest `pg_last_wal_receive_lsn()`: it has every change
sent to a subscriber. Promoting a standby that is further behind leaves
subscribers with rows the new primary never had.

### `spock.failover_slots_naptime`

How long the `spock_failover_slots` worker sleeps between slot-synchronization
passes, in milliseconds. A smaller value keeps the standby's synchronized slots
closer to the primary — narrowing the window in which a promotion can find a
stale slot — at the cost of more frequent sync passes. Default: `1000` (1s).
Range: `1`–`3600000`. Settable at runtime with `SIGHUP` (reload).

```ini
spock.failover_slots_naptime = 1000
```

Used whenever the Spock worker is running: PostgreSQL 15 and 16 always;
PostgreSQL 17 when native slotsync is not active (either
`spock.use_native_failover_slots` is `off`, or it is `on` but
`sync_replication_slots` is not enabled).

### `spock.failover_slots_feedback_naptime`

Shorter retry interval, in milliseconds, used instead of
`spock.failover_slots_naptime` while the standby has not yet received or fed
back the WAL a slot needs. Default: `10000` (10s). Range: `1`–`3600000`.
Settable at runtime with `SIGHUP` (reload). The worker waits for the shorter
of the two intervals, so this setting shortens the wait only when you set it
below `spock.failover_slots_naptime`; with the default values it has no
effect.

```ini
spock.failover_slots_feedback_naptime = 10000
```

### `spock.failover_slots_recreate_invalidated`

Whether the `spock_failover_slots` worker drops and recreates a synchronized
slot whose copy on the standby was invalidated, for example because the
standby removed WAL or the primary removed catalog rows the copy still
needed. Such a copy looks current but cannot serve a subscriber after a
promotion. With the default `on`, the worker reports it with a WARNING,
drops it and creates it again from the primary. The new copy stays a
temporary slot until the primary's slot has caught up with it, while the
worker keeps synchronizing the other slots; if the standby is promoted
before then, the copy is dropped. A temporary copy belongs to the worker
process: if the worker exits for any reason, for example because the
primary is restarting and cannot be reached, the copy is dropped with it,
and the worker that the postmaster starts 15 seconds later creates it again
at the standby's position of that time, which the primary's slot has to
pass again. If a temporary copy is invalidated while the worker holds it,
PostgreSQL terminates the worker to release the slot, with the same
effect. With `off`, the worker
leaves the copy as it is and reports it once, so it can be looked at
before anything is dropped; it is recreated on the first pass after the
setting is turned back on. Settable at runtime with `SIGHUP` (reload).

Used wherever the Spock worker synchronizes slots, which on v5 is every
PostgreSQL version unless `spock.use_native_failover_slots` is on and native
slot sync has taken over; there this setting is ignored.

```ini
spock.failover_slots_recreate_invalidated = on
```

### `spock.failover_slots_database`

The database the `spock_failover_slots` worker connects to on the standby.
A synchronized slot copy holds the primary's positions, but not the
snapshot the primary saved for the slot, which physical replication does
not carry. After a promotion, decoding from such a copy has to build a new
snapshot, and transactions that commit before it is consistent are never
sent to the subscriber. When this setting names a database, the worker
decodes each copy's WAL on the standby, as PostgreSQL 17's native slot sync
does, so the copy only points at positions where the standby has saved a
snapshot of its own. A new copy is made persistent only once that
snapshot is consistent. While a transaction older than a copy's
`restart_lsn` is still open on the primary, decoding cannot reach a
consistent snapshot; the copy is reported once and left as it is until
the transaction ends, and the worker goes on with the other slots.

On PostgreSQL 16 this must be the database the synchronized slots belong
to, normally the Spock database. Copies in another database, and every copy
when the setting is empty, are synchronized without the check and reported
once with a WARNING. The standby also needs `wal_level = logical`.
PostgreSQL 15 cannot decode WAL on a standby, so there the check is not
available and each copy is noted once in the log instead. Default: empty.
Requires a restart.

On PostgreSQL 16 and later the worker stays connected to this database on
every node where the setting is present, including a primary, where it
otherwise sleeps, and a standby where native slot sync has taken over. As
with any open connection, `DROP DATABASE`, `ALTER DATABASE ... RENAME` and
`CREATE DATABASE ... TEMPLATE` on that database then fail. Stopping the
worker frees the database only until it restarts 15 seconds later; use
`DROP DATABASE ... WITH (FORCE)`, or clear the setting and restart the
server.

If connecting fails, for example because the database does not exist or
does not accept connections, the worker reports it and carries on without
the check. While it synchronizes slots on a standby, it tries again as
soon as the database exists and accepts connections. A background worker
cannot connect to a database once it is running, so the worker restarts to
do so, and no slot is synchronized for about 15 seconds. If connecting
fails although the database looks available, the worker tries again at
once the first time, then after one minute, doubling up to five minutes.
Correcting the setting itself still requires a restart of the server.

The check is made on PostgreSQL 16 and later while the Spock worker
synchronizes the slots. Where native slot sync has taken over, the worker
still connects but makes no check. On PostgreSQL 15 this setting is ignored.

On PostgreSQL 17 and later, once the worker has taken over from native slot
sync, a copy that native slot sync made is synchronized like any other, but a
standby cannot drop it. If the primary drops that slot, the worker leaves
the copy and reports it once; it is dropped on the promoted node.

```ini
spock.failover_slots_database = 'pgedge'
```

### `spock.include_ddl_repset`

`spock.include_ddl_repset` enables spock to automatically add tables to
replication sets at the time they are created on each node. Tables with
primary keys will be added to the `default` replication set, and tables
without primary keys will be added to the `default_insert_only` replication
set. Altering a table to add or remove a primary key will make the correct
adjustment to which replication set the table is part of. Setting a table to
unlogged will remove it from replication. Detaching a partition will not
remove it from replication.

### `spock.log_origin_change`

`spock.log_origin_change` indicates whether changes to a row's
origin should be logged to the PostgreSQL log. Rows may be being updated
locally by regular SQL operations, or by replication from apply workers.
Note that rows that are changed locally (not from replication) have the
origin value of 0.

The default of `none` is recommended because otherwise the amount of entries
may become numerous. The other options allow for monitoring when updates
occur outside expected patterns.

The following configuration values are possible:

- `none` (the default) - do not log any origin change information.
- `remote_only_differs` - only log origin changes when the existing row was
  from one remote publisher and was changed by another remote publisher.
- `since_sub_creation` - log origin changes whether a publisher changed a
  row that was previously from another publisher or updated it locally, but
  only since the time when the subscription was created.

### `spock.save_resolutions`

`spock.save_resolutions` is a boolean value (the default is `false`) that
logs all conflict resolutions to the `spock.resolutions` table. You can
change this option by reloading the server configuration.

### `spock.stats_max_entries`

`spock.stats_max_entries` specifies the maximum number of entries that can
be stored into the Spock channel statistic. This option can only be set when
the postmaster starts.  The parameter accepts values from `-1` to `INT_MAX`
(the default is `-1`).

### `spock.temp_directory`

`spock.temp_directory` defines the system path where temporary files needed
for schema synchronization are written. This path needs to exist and be
writable by the user running Postgres. The default is `empty`, which tells
Spock to use the default temporary directory based on environment or
operating system settings.

### `spock.use_spi`

If you're using Spock version 5.x, do not set `spock.use_spi = on`. The
setting requires the `error` conflict resolver, which Spock 5 disables; if
you set `spock.use_spi = on`, the apply workers crash when they start, and
the server restarts repeatedly. If a node is in that state, set
`spock.use_spi = off` in `postgresql.conf` (or remove any mention of the
parameter from the `postgresql.conf` file). Then stop the server with
`pg_ctl stop -m immediate`, because a normal restart can hang while the
workers are crashing, and start it again. Replication resumes, including the
changes made while the node was down. Spock 6 removes this parameter.


