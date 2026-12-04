## Creating a Subscriber Node with pg_basebackup

Spock supports creating a subscriber node by cloning the provider with [`pg_basebackup`](https://www.postgresql.org/docs/current/app-pgbasebackup.html) and starting it as a Spock subscriber. Use the `spock_create_subscriber` utility (located in the `bin` directory of your pgEdge platform installation) to register the node.

### Synopsis:

  `spock_create_subscriber [OPTION]...`

**Options**

Specify the following options as needed.

| Option   | Description
|----------|-------------
| `-D`, `--pgdata=DIRECTORY` | The `data` directory to be used for new node. This can be either an empty/non-existing directory, or a directory populated using the `pg_basebackup -X stream` command. A directory in which a PostgreSQL server is running, such as a standby of the source, is refused and left running.
| `--databases`              |  An optional list of databases to replicate.
| `-n`, `--subscriber-name=NAME` | The name of the newly created subscriber.
| `--subscriber-dsn=CONNSTR` | A connection string to the newly created subscriber.
| `--provider-dsn=CONNSTR` | A connection string to the provider.
| `--replication-sets=SETS` | A comma-separated list of replication set names.
| `--apply-delay=DELAY` | The apply delay in seconds (by default 0).
| `--drop-slot-if-exists` | Drop replication slot of conflicting name.
| `-s`, `--stop` | Stop the server once the initialization is done.
| `-v` | Increase logging verbosity.
| `--extra-basebackup-args` | Additional arguments to pass to `pg_basebackup`. Safe options are: `-T`, `-c`, `--xlogdir`/`--waldir`
| `--text-types` | Transfer all column values as text rather than binary during initial sync. Use this when provider and subscriber differ in endianness or type representation.

**Configuration files overrides**

You can use the following options to override the location of the configuration files.

| Option   | Description
|----------|-------------
|`--hba-conf` | path to the new `pg_hba.conf`
| `--postgresql-conf` | path to the new `postgresql.conf`
| `--postgresql-auto-conf` | settings to override in `postgresql.auto.conf`
| `--recovery-conf` | path to the template recovery configuration

Unlike `spock.sub_create`'s other data sync options, this method of cloning ignores replication sets and copies all tables on all databases. However, it's often much faster, especially over high-bandwidth connections.

**New node configuration**

After the configuration overrides are applied, the utility checks the new node's configuration and stops if `wal_level` is not `logical` or `shared_preload_libraries` does not include `spock`. With `--bidirectional`, `track_commit_timestamp` must also be `on`.

### Joining a multi-master cluster

With `--bidirectional`, the utility joins the new node to an existing multi-master cluster: the new node subscribes to every existing node, and every existing node subscribes to it. The provider named by `--provider-dsn` is the source node; the other nodes are discovered from its subscriptions. The replication sets are taken from the source's subscriptions, so `--replication-sets`, `--apply-delay` and `--text-types` cannot be combined with `--bidirectional`.

| Option   | Description
|----------|-------------
| `--bidirectional` | Join an existing multi-master cluster.
| `--stall-timeout=SECS` | Once PostgreSQL accepts connections, the number of seconds without replay progress before giving up (default 1800). A single large transaction is sent only at commit, so while the provider decodes it the join shows no progress; raise this value when the source has bulk writers. It does not bound PostgreSQL's own startup. Use `--max-wait` for a hard ceiling.
| `--max-wait=SECS` | A hard ceiling, in seconds, on the catchup wait after the connection is made (default: unbounded). It does not bound PostgreSQL's own startup. The utility's connections use TCP keepalives, so a peer that disappears from the network while a check is in flight ends the run with a connection error within about a minute. That does not apply to a connection over a Unix-domain socket, nor to a server that is still reachable but has stopped answering; the ceiling is checked between checks, not inside one.  It also bounds the creation of the replication slots on the source and the peers, which waits for the write transactions that were running when it started; the wait ends with a message that says so.
| `--skip-disk-space-check` | Before the base backup, the utility compares the free space in the `--pgdata` filesystem with an estimate of the copy: the total size of the source's databases plus 10% for the WAL streamed during the copy. This is an early warning, not an exact figure: it assumes an uncompressed copy that lands entirely on the `--pgdata` filesystem. If the check fails, free up space or choose another `--pgdata`; when the backup or the filesystem compresses it, or tablespaces are copied to other filesystems, check the space yourself and use this option to proceed. If the check cannot be made, the utility says so and goes on. |

`--subscriber-dsn` must be an address the existing nodes can use to connect back to the new node. The join requires:

- Spock 6.0.0 or later on every node.
- `track_commit_timestamp = on` on the source and on every peer.
- Every node in the cluster subscribed to every other node, with all those subscriptions replicating.
- Every change committed on the source when the check starts has been confirmed by each of the source's existing outbound Spock slots. The utility waits for them to catch up, and stops if no outbound slot makes progress for 30 seconds.
- Room for the join on the existing nodes: on the source, a free replication slot for the logical slot and one for the base backup (none for the backup with `--no-slot` in `--extra-basebackup-args`) and two free WAL senders; on each peer, one free slot and one free WAL sender. `wal_level = logical` on all of them.
- A new-node configuration that fits: the new node gets one replication slot and one WAL sender for the source and each peer, so `max_replication_slots` and `max_wal_senders` must be at least the number of existing nodes. The utility reads both from the source and from `--postgresql-conf` and `--postgresql-auto-conf`. The port of `--subscriber-dsn` must be the port the new node will listen on, which is the source's unless an override file sets `port`. A value the source took from its own command line or environment is not inherited, so the new node uses the built-in default for it. The utility reads these files line by line and does not follow `include`, `include_dir` or `include_if_exists`: a setting made in an included file is not seen, and the check uses the source's value or the default instead. Set `max_replication_slots`, `max_wal_senders` and `port` directly in the file you pass if the check is to see them.
- No server listening at `--subscriber-dsn`, no slot of the join's name on the source (unless `--drop-slot-if-exists`), and no leftover subscription, slot or node entry of the new node's name from an earlier attempt on the source or a peer.
- Exactly one Spock database on the source. To check this, the utility connects to every non-template database of the source with the same credentials as for the join, so that account must be allowed to connect to each of them. A database it cannot check stops the join.
- The same replication sets, with the same tables, row filters and table schemas, on the source and on each peer. Replication set names must not contain commas.

Whatever `spock.exception_behaviour` the cluster uses, the new node runs with `sub_disable` from the moment Spock starts on it until the forwarding through the source has been cleared, and then returns to its configured value. Until then it applies exactly what the source committed, on a copy of the source, so a failed apply means the new node is not a faithful copy; under `discard` or `transdiscard` the failed transaction would be dropped and the join would still report success. Any apply failure in that stretch is a hard join failure: run `--cleanup`, fix the cause and retry. The configured value is recorded in the manifest before it is changed. If the utility dies after the override and before the restore, `--cleanup` puts the recorded value back on the node, whose data directory it keeps.

Until the join completes, keep the new node unreachable by other clients, for example with a private address or a restrictive `pg_hba.conf` set through `--hba-conf` or `--postgresql-conf`; the utility does not do this.

With or without `--bidirectional`, the source instance must have no enabled native (non-spock) logical subscriptions: the backup would copy them, and on the new node they would compete with the source for their upstream slots. The utility stops if it finds one. Transactions that were prepared on the source when the restore point was taken are rolled back on the new node, in the database it is joining; they reach the new node by replication when the source commits them.

The utility records the objects it creates on the other nodes in `spock_bidirectional_manifest.json` in `--pgdata`, and in `<pgdata>.spock_bidir_pending.json` until the base backup is complete.

### Required privileges and access

The utility connects with the role named in each connection string and runs superuser-only operations with it, so each of these roles must be a superuser:

| Connection string | What the utility does with the role |
|-------------------|-------------------------------------|
| `--provider-dsn` (the source) | Creates the logical replication slot and the restore point; reads `pg_replication_slots` and `pg_replication_origin_status`; runs Spock functions. `pg_basebackup` uses the same role over a replication connection. |
| `--subscriber-dsn` (the new node) | Changes the node's configuration with `ALTER SYSTEM`; drops the Spock catalog it inherited in the backup, and the replication origins; creates the node and its subscriptions. |
| The address of each peer, as recorded in the source's `spock.node_interface` (with `--bidirectional`) | Creates a replication slot and sync events on the peer, and the peer's reverse subscription. |

With `--bidirectional`, the utility checks that the role is a superuser on the source and on every peer before it creates anything there, and stops with a message that names the role and the node. A replication-only role fails that check.

The base backup needs a `replication` entry in the source's `pg_hba.conf` that lets the role connect from the new node. For the join, every existing node must be able to connect to `--subscriber-dsn`, and the new node must be able to connect to every existing node; set `--hba-conf` for the new node accordingly.

The utility creates these objects:

- On the source: a logical replication slot (named by `spock.spock_gen_slot_name()`), and with `--bidirectional` the source's reverse subscription to the new node and sync events.
- On each peer, with `--bidirectional`: a replication slot for the new node's direct subscription, sync events, and the peer's reverse subscription to the new node.
- On the new node: the Spock node, and its subscriptions to the source and to each peer.

### What the join does not guard against

The utility checks the cluster at the start of the join and verifies the dataflow at the end. It does not watch the cluster in between, so keep these three points in mind:

- **Membership changes.** The utility reads the list of the cluster's nodes once, before the base backup. It does not detect a node that another join or an administrator adds or removes while the join runs, and the new node can end up without a subscription to a node that was added meanwhile. Run joins one at a time, and do not add or remove nodes while one runs. If it happened anyway, compare `spock.sub_show_status()` on the new node with the list of nodes, create the missing subscription, or run `--cleanup` and start the join again.
- **A peer's slot invalidated or dropped during the join.** The utility creates one replication slot on each peer for the new node's direct subscription. If the slot is dropped, or invalidated because it fell more than the peer's `max_slot_wal_keep_size` behind, the subscription never streams. The join does not notice this when it enables the subscription. It fails at the final verification, because a marker written on that peer does not reach the new node, and reports a stalled wait. Run `--cleanup` to remove what the join created, fix the peer, and start again. Keep `max_slot_wal_keep_size` on the peers large enough for the whole join.
- **The forwarding clear.** After the catchup, the utility stops the source from forwarding the peers' changes and waits until the source accepts a new connection for the catchup subscription. If the source cannot report the previous connection, the utility accepts the first connection it sees. The window is narrow. If a join is interrupted around this step, run `--cleanup` and start it again from scratch.

### Examples

Convert a physical copy of a provider into a logical subscriber. The utility takes the base backup itself, so `--pgdata` is a new or empty directory:

```bash
spock_create_subscriber \
    --pgdata=/var/lib/postgresql/data_n2 \
    --subscriber-name=n2 \
    --subscriber-dsn="host=n2.example.com port=5432 dbname=app user=spock_admin" \
    --provider-dsn="host=n1.example.com port=5432 dbname=app user=spock_admin" \
    --postgresql-conf=/etc/postgresql/n2/postgresql.conf \
    --hba-conf=/etc/postgresql/n2/pg_hba.conf
```

Join a new node to an existing multi-master cluster through `n1`. The other nodes are discovered from `n1`:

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

The existing nodes use `--subscriber-dsn` to connect back to the new node, so it must work from their hosts: include the password in the string, or provide it through a password file on those hosts. For the utility's own connections, a password file or the `PGPASSWORD` environment variable also works. `pg_basebackup` is started with `--no-password`: it never asks for a password, so a source that requires one must be reachable through the connection string, `PGPASSWORD` or a password file, or the backup fails with a message instead of waiting for input.
