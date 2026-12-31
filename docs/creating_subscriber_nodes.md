## Creating a Subscriber Node from a Base Backup or a Standby

Use `spock_create_subscriber` to create a Spock logical subscriber from a physical copy of an existing node. The utility can set up a one-way subscription to the provider or add the new subscriber to an existing Spock multi-master cluster with subscriptions in both directions. The utility is installed in the `bin` directory of your pgEdge platform installation. Run it on the host that will run the new node. The local directory you pass to `--pgdata` determines which starting point the utility uses.

| Starting point | What to pass to `--pgdata` | What the utility does |
|----------------|----------------------------|-----------------------|
| Take a new base backup from the running provider | An empty directory or a path that does not exist | Runs [`pg_basebackup`](https://www.postgresql.org/docs/current/app-pgbasebackup.html) against `--provider-dsn` with WAL streaming. The provider can stay online and accept writes during the backup. |
| Reuse an existing base backup | A directory populated earlier with `pg_basebackup -X stream` from the same provider | Uses the backup in place. Keep this directory offline until the utility starts it. |
| Convert an existing physical standby | The data directory of a cleanly stopped physical standby of the provider | Uses the standby in place. See [Converting an existing physical standby](#converting-an-existing-physical-standby). |

Only the first path runs `pg_basebackup`. With all three starting points, the utility replays WAL to a restore point on the provider, promotes the copy to a PostgreSQL primary, and configures Spock logical replication. Promotion ends physical standby replication. The utility modifies `--pgdata` in place, so use a separate copy if you need to preserve the original backup or retain a physical standby. Copies made by other backup tools, such as pgBackRest, have not been tested.

Both replication modes work from a new backup or a stopped standby. A one-way subscriber made from an existing backup is the one combination without a dedicated test. See [Joining a multi-master cluster](#joining-a-multi-master-cluster) for the `--bidirectional` requirements.

### Synopsis

  `spock_create_subscriber [OPTION]...`

**Options**

Creating a subscriber requires `--pgdata`, `--subscriber-name`, `--provider-dsn`, and `--subscriber-dsn`.

| Option   | Description |
|----------|-------------|
| `-D`, `--pgdata=DIRECTORY` | The data directory for the new node. Use an empty or new directory, an existing base backup, or a cleanly stopped physical standby, as described above. The utility leaves a running PostgreSQL server alone and rejects its data directory. |
| `--databases=DB[,DB...]` | Comma-separated database names. These override the database in the connection strings. If omitted, `--provider-dsn` must specify a database. `--bidirectional` accepts one database. |
| `-n`, `--subscriber-name=NAME` | The name of the newly created subscriber. |
| `--subscriber-dsn=CONNSTR` | Connection string to the server the utility starts in `--pgdata`. |
| `--provider-dsn=CONNSTR` | Connection string to the running provider. |
| `--replication-sets=SETS` | A comma-separated list of replication set names. The default in one-way mode is `default,default_insert_only,ddl_sql`. |
| `--apply-delay=DELAY` | The apply delay in seconds, from 0 to 86400. The default is 0. |
| `--drop-slot-if-exists` | Drop the conflicting logical replication slot on the provider before creating the new slot. |
| `-s`, `--stop` | Stop the new node after initialization succeeds. |
| `-v` | Increase logging verbosity. Repeat as `-v -v` to trace the queries the utility runs and their result status. |
| `--extra-basebackup-args=ARGS` | Additional arguments for the `pg_basebackup` command the utility runs when taking a new backup. Examples include `-T`, `-c`, and `--waldir`. The utility rejects the string if it contains a shell metacharacter (`;`, `\|`, `&`, `` ` ``, `$`, `(`, `)`, `<`, `>`, `{`, `}`, or a newline). It is not used when `--pgdata` already holds a copy, except that `--bidirectional` preflight reads it to count the backup's slot. |
| `--text-types` | Transfer column values as text during logical replication on the one-way subscription. The initial data comes from the physical copy and WAL replay. |

**Configuration file overrides**

| Option   | Description |
|----------|-------------|
| `--hba-conf=FILE` | Replace `pg_hba.conf` with the contents of `FILE`. |
| `--postgresql-conf=FILE` | Replace `postgresql.conf` with the contents of `FILE`. |
| `--postgresql-auto-conf=FILE` | Append the contents of `FILE` to `postgresql.auto.conf`. These settings take precedence over earlier settings in that file and over `postgresql.conf`. |
| `--recovery-conf=FILE` | Append recovery settings from `FILE` to `postgresql.auto.conf` before adding the restore target. Supplying this file skips the generated `primary_conninfo`. Set it explicitly if recovery needs to stream WAL from the provider. |

The physical copy contains all databases and tables. Database and replication-set selection governs the logical subscriptions the utility creates after promotion.

### New node configuration

After the configuration overrides are applied, the utility checks the new node's configuration and stops if `wal_level` is not `logical` or `shared_preload_libraries` does not include `spock`. With `--bidirectional`, `track_commit_timestamp` must also be `on`. This check runs `postgres -C`, so unlike the preflight file reader described under [Joining a multi-master cluster](#joining-a-multi-master-cluster), it follows included files. It runs after the directory is prepared and the logical slot exists on the source, so a failure leaves that state behind. After a failed bidirectional run, run `--cleanup`; after a failed one-way run, drop the slot with `--drop-slot-if-exists` on the retry.

The source instance must have no enabled native (non-Spock) logical subscriptions. Physical copies carry them over, and the promoted node would compete with the source for their upstream slots. The utility also rejects user objects that depend on Spock extension members and would be dropped when it replaces the copied Spock configuration. Prepared transactions from the restore point are rolled back in the databases being configured on the new node. Their changes can arrive through logical replication when the source commits them.

### Joining a multi-master cluster

Use `--bidirectional` to add a new node to an existing Spock multi-master cluster. The utility creates logical subscriptions from the new node to every existing node and from every existing node back to the new node. You can start with a new base backup, an existing base backup, or a cleanly stopped physical standby.

Set `--provider-dsn` to the running cluster member from which the physical copy was taken, or, for a standby, the member the standby follows. Its system identifier must match the copy's. That member is the source for WAL recovery. The utility discovers the other members and derives the replication sets from the source's subscriptions. Leave `--replication-sets`, `--apply-delay`, and `--text-types` unset for a bidirectional join.

| Option   | Description |
|----------|-------------|
| `--bidirectional` | Join an existing multi-master cluster. |
| `--stall-timeout=SECS` | Seconds without progress before a wait is considered stalled. The default is 1800. During physical recovery, timing begins once PostgreSQL accepts connections. During logical catchup, the provider may take time to decode a large transaction before sending it at commit. Raise this value if bulk writes cause false stalls. |
| `--max-wait=SECS` | Time limit for each wait: the wait for physical recovery to reach the restore point (the longest wait for a standby), each catchup or verification wait, and each logical slot creation. The default is 0 (unbounded). The wait timers start after connection and are checked between queries. PostgreSQL startup and the backup have their own timing. Slot creation can wait for write transactions that were already running. |
| `--cleanup` | Clean up a failed or interrupted bidirectional join using its manifest or pending record. See [Recovering from a failed bidirectional join](#recovering-from-a-failed-bidirectional-join). |
| `--skip-disk-space-check` | Skip the free-space check when the utility takes a new backup. The estimate uses the total size of the source's databases plus 10% for streamed WAL and assumes an uncompressed copy on the `--pgdata` filesystem. Check available space separately if you use compression or place tablespaces on other filesystems. If the utility cannot make the estimate, it reports this and continues. |

`--subscriber-dsn` must be an address the existing nodes can use to connect back to the new node. The join requires:

- Spock 6.0.0 or later on every node.
- `track_commit_timestamp = on` on the source and on every peer.
- Every node in the cluster subscribed to every other node, with all those subscriptions replicating.
- Every change committed on the source when the check starts has been confirmed by each of the source's existing outbound Spock slots. The utility waits for them to catch up, and stops if no outbound slot makes progress for 30 seconds.
- The source needs two free WAL senders and normally two free replication slots at preflight. The check counts one slot for logical replication and, only when the utility takes a backup, one for the temporary backup slot. It counts one fewer slot if `--drop-slot-if-exists` will replace the existing logical slot, and one fewer if `--extra-basebackup-args` contains `--no-slot`, `--slot`, or `-S` anywhere in the string. The check does not verify that a named slot exists. Each peer needs one free slot and one free WAL sender. All existing nodes need `wal_level = logical`.
- On the new node, `max_replication_slots` and `max_wal_senders` must each be at least the number of existing nodes. The port in `--subscriber-dsn` must match the new node's listening port. These checks of the new node, the slot counts and the WAL sender counts run only with `--bidirectional`; a one-way run does not check the port ahead of time. For a supplied backup or standby, preflight reads the directory's own configuration files and the overrides, using built-in defaults for settings absent from those files. For a backup taken by the utility, preflight starts with the source's configuration and applies the overrides. Values from the source's command line or environment fall back to built-in defaults unless set by an override. The preflight file reader skips `include`, `include_dir`, and `include_if_exists`. Set `max_replication_slots`, `max_wal_senders`, and `port` directly in the configuration files that preflight reads if they would otherwise come from an included file.
- No server listening at `--subscriber-dsn`, no slot of the join's name on the source (unless `--drop-slot-if-exists`), and no leftover subscription, slot or node entry of the new node's name from an earlier attempt on the source or a peer.
- Exactly one database on the source with a Spock node configured. The utility uses the join credentials to check every other non-template database. A database it cannot check stops the join.
- The same replication sets, with the same tables, row filters and table schemas, on the source and on each peer. Replication set names must not contain commas.

Whatever `spock.exception_behaviour` the cluster uses, the new node runs with `sub_disable` from the moment Spock starts on it until the forwarding through the source has been cleared, and then returns to its configured value. Until then it applies exactly what the source committed, on a copy of the source, so a failed apply means the new node is not a faithful copy; under `discard` or `transdiscard` the failed transaction would be dropped and the join would still report success. Any apply failure in that stretch is a hard join failure: run `--cleanup`, fix the cause and retry. The configured value is recorded in the manifest before it is changed. If the utility dies after the override and before the restore, `--cleanup` puts the recorded value back on the node, whose data directory it keeps.

Until the join completes, keep the new node unreachable by other clients, for example with a private address or a restrictive `pg_hba.conf` set through `--hba-conf` or `--postgresql-conf`; the utility does not do this.

### Recovering from a failed bidirectional join

The utility first records the source slot in `<pgdata>.spock_bidir_pending.json`, next to the target directory. After it prepares the directory, it writes `spock_bidirectional_manifest.json` inside `--pgdata` and removes the pending record. This applies whether the utility takes a new backup or uses an existing directory.

For a failed or interrupted join, run `spock_create_subscriber --bidirectional --cleanup --pgdata=DIRECTORY`. The utility uses the record to remove the join's unfinished node, subscription, and slot state, and stops PostgreSQL in `--pgdata` if it is running. It retains the data directory and any external tablespace or `--waldir` directories. If cleanup is incomplete, resolve the errors and rerun it. A `No manifest found` message means there was no record to act on. Before discarding any directories, verify that cleanup succeeded and that the paths belong to the failed attempt.

`--cleanup` refuses a manifest that records a completed join or names a different node from the supplied `--subscriber-name`. To remove a completed node, drop its subscriptions and the reverse subscriptions on the other nodes with `spock.sub_drop()`, drop the node with `spock.node_drop()`, then stop the server and remove its data directory.

A new join refuses a `--pgdata` that already holds a manifest or pending record, and names the record's node. Run cleanup first if the record belongs to an interrupted join into that directory. A supplied backup or standby of a node that was itself joined with this utility carries that node's manifest, and the utility refuses it. If you are sure the manifest was copied from another node, delete it and retry. The utility removes the source's inherited manifest automatically only when it takes the backup itself.

### Converting an existing physical standby

The standby is the server you are converting. Stop it and pass its local data directory as `--pgdata`. Keep `--provider-dsn` pointed at the running source, and use `--subscriber-dsn` for the address where the converted node will listen. The utility starts the stopped standby's data directory, catches it up to the restore point, and promotes it to a primary in place. The resulting node receives future changes through its Spock subscriptions.

To convert a standby into a new node:

1. Check that the standby is a copy of the provider and uses the same PostgreSQL major version and Spock version. The utility checks that the system identifiers match and rejects a directory on a later timeline than the provider's. Check the [new node configuration](#new-node-configuration) before proceeding.
2. Let the standby catch up to shorten replay, then stop it cleanly with `pg_ctl stop -D DIRECTORY -m fast`. The source can keep accepting writes while you convert the standby. The converted node gets changes through WAL replay up to the restore point and through Spock logical replication after that, according to its replication sets.
3. Set the port in the standby's configuration or in a file supplied through `--postgresql-conf` or `--postgresql-auto-conf`. Use that port in `--subscriber-dsn`. Preserve the settings the new node needs if you replace `postgresql.conf`.
4. Run the utility with `--pgdata` set to the stopped standby's directory. Include `--bidirectional` to join an existing multi-master cluster, or omit it to subscribe to the provider only. The utility reports that it will promote the physical standby when it finds `standby.signal` in the directory.
5. If recovery uses the standby's physical replication slot, the utility leaves that slot on the source after promotion. The slot can continue retaining WAL. After the conversion succeeds, confirm that the slot is no longer needed before dropping it on the source with `SELECT pg_drop_replication_slot('SLOT')`.

If the files the new node starts with name a slot through `primary_slot_name`, the utility checks that the slot exists on the provider, is physical, still has its WAL, and is inactive. An unusable slot stops the run before the utility creates the logical slot. Verify `--provider-dsn`, then make the intended physical slot usable or clear the setting explicitly with `primary_slot_name = ''` in a `--postgresql-auto-conf` file. An omitted setting leaves any earlier value in effect. Any WAL missing from the local copy must still be available from the provider or an archive, even if you recreate the slot. The check applies to any directory you supply, such as a backup taken with `pg_basebackup -R -S`, not only to a standby. It reads `postgresql.conf`, `postgresql.auto.conf`, and their overrides. It skips included files and runs before `--recovery-conf` is applied.

If an earlier attempt already promoted the copy, retry with a fresh physical copy of the source. For an incomplete bidirectional join, run [cleanup](#recovering-from-a-failed-bidirectional-join) first. For a one-way run, use a fresh directory for the retry.

### Required privileges and access

The utility connects with the role named in each connection string and runs superuser-only operations with it, so each of these roles must be a superuser:

| Connection string | What the utility does with the role |
|-------------------|-------------------------------------|
| `--provider-dsn` (the source) | Creates the logical replication slot and restore point, reads `pg_replication_slots` and `pg_replication_origin_status`, and runs Spock functions. `pg_basebackup` uses the same role over a replication connection. |
| `--subscriber-dsn` (the new node) | Applies settings with `ALTER SYSTEM`, removes copied Spock configuration and replication origins, and creates the node and its subscriptions. |
| The address of each peer, as recorded in the source's `spock.node_interface` (with `--bidirectional`) | Creates a replication slot and sync events on the peer, and the peer's reverse subscription. |

With `--bidirectional`, the utility checks that the role is a superuser on the source and on every peer before it creates anything there, and stops with a message that names the role and the node. A replication-only role fails that check.

Both `pg_basebackup` and physical WAL streaming during recovery need a `replication` entry in the provider's `pg_hba.conf` that lets the role connect from the new node. This includes recovery from an existing backup or standby when additional WAL must be streamed. For a bidirectional join, every existing node must be able to connect to `--subscriber-dsn`, and the new node must be able to connect to every existing node. Set `--hba-conf` for the new node accordingly.

For bidirectional joins, the existing nodes use `--subscriber-dsn` to connect back to the new node. Supply the password in that connection string or through a password file on those hosts. The utility's own connections can use a password file or `PGPASSWORD`. When the utility runs `pg_basebackup`, it passes `--no-password`. If the source requires a password, supply it through the provider connection string, `PGPASSWORD`, or a password file so the backup can connect without a prompt.

The utility creates a logical replication slot on the source and creates the Spock node and its subscription to the source on the new node. A bidirectional join also creates a slot on each peer, direct subscriptions from the new node to each peer, reverse subscriptions from the source and each peer to the new node, and sync events to verify replication.

### What the join does not guard against

The utility checks the cluster at the start of the join and verifies the dataflow at the end. It does not watch the cluster in between, so keep these three points in mind:

- **Membership changes.** The utility reads the list of cluster nodes once, during preflight. Run joins one at a time and keep membership fixed while a join is in progress. If membership changes during a join, compare `spock.sub_show_status()` on the new node with the current membership. For a completed join, reconcile the subscriptions on the affected nodes. For an incomplete join, run `--cleanup` before retrying.
- **A peer's slot invalidated or dropped during the join.** The utility creates one replication slot on each peer for the new node's direct subscription. A dropped slot or one invalidated by `max_slot_wal_keep_size` can stall the wait for the subscription to start or the final dataflow verification. Run `--cleanup`, fix the cause on the peer, and start again. Keep `max_slot_wal_keep_size` on the peers large enough for the whole join.
- **The forwarding clear.** After the catchup, the utility stops the source from forwarding the peers' changes and waits until the source accepts a new connection for the catchup subscription. If the source cannot report the previous connection, the utility accepts the first connection it sees. The window is narrow. If a join is interrupted around this step, run `--cleanup` and start it again from scratch.

### Examples

#### Take a new base backup and create a one-way subscriber

Run this on `n2` with a new or empty `--pgdata` directory. The utility backs up the running provider `n1` and creates `n2` as its logical subscriber.

```bash
spock_create_subscriber \
    --pgdata=/var/lib/postgresql/data_n2 \
    --subscriber-name=n2 \
    --subscriber-dsn="host=n2.example.com port=5432 dbname=app user=spock_admin" \
    --provider-dsn="host=n1.example.com port=5432 dbname=app user=spock_admin" \
    --postgresql-conf=/etc/postgresql/n2/postgresql.conf \
    --hba-conf=/etc/postgresql/n2/pg_hba.conf
```

#### Reuse an existing base backup and create a one-way subscriber

If you already have a backup of `n1` made with `pg_basebackup -X stream`, use its directory as `--pgdata` in the preceding example. To prepare a backup separately, run the following on `n2`, then run the preceding `spock_create_subscriber` command with the same `--pgdata`. The utility uses the populated directory in place. Keep it offline and ensure that any additional WAL needed to reach the restore point is available when you run the conversion.

```bash
pg_basebackup -X stream \
    -D /var/lib/postgresql/data_n2 \
    -d "host=n1.example.com port=5432 dbname=app user=spock_admin"
```

#### Take a new base backup and join a multi-master cluster

Run this on `n3` with a new or empty `--pgdata` directory. The utility takes a backup from `n1` and discovers the other cluster members from `n1`'s subscriptions. To use an existing backup of `n1` for the same join, point `--pgdata` at that backup's directory.

```bash
spock_create_subscriber --bidirectional \
    --pgdata=/var/lib/postgresql/data_n3 \
    --subscriber-name=n3 \
    --subscriber-dsn="host=n3.example.com port=5432 dbname=app user=spock_admin" \
    --provider-dsn="host=n1.example.com port=5432 dbname=app user=spock_admin" \
    --postgresql-conf=/etc/postgresql/n3/postgresql.conf \
    --hba-conf=/etc/postgresql/n3/pg_hba.conf \
    --stall-timeout=1800
```

#### Convert a physical standby into a logical node

On the standby host, stop the standby before converting it. This example joins the converted node to the multi-master cluster. Omit `--bidirectional` to convert the standby into a one-way subscriber of `n1`.

```bash
pg_ctl stop -D /var/lib/postgresql/standby_of_n1 -m fast
```

Once the standby has stopped, run the conversion.

```bash
spock_create_subscriber --bidirectional \
    --pgdata=/var/lib/postgresql/standby_of_n1 \
    --subscriber-name=n3 \
    --subscriber-dsn="host=n3.example.com port=5432 dbname=app user=spock_admin" \
    --provider-dsn="host=n1.example.com port=5432 dbname=app user=spock_admin"
```

#### Clean up a failed bidirectional join

Pass the `--pgdata` path from the failed attempt. Inspect the cleanup result before removing the failed attempt's directories.

```bash
spock_create_subscriber --bidirectional --cleanup \
    --pgdata=/var/lib/postgresql/data_n3
```
