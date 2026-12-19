# Tutorial: Updating the Postgres Version with a Rolling Update

Zodan's `add_node` and `remove_node` procedures move data between nodes
regardless of which PostgreSQL major version each node runs. Because
of this, the same node-replacement strategy used to roll a Spock
version forward also upgrades PostgreSQL itself. During the upgrade,
you:

- build a replacement node on the target PostgreSQL major version.
- add it to the cluster.
- confirm it is replicating.
- remove the node it replaces.

Since the replacement node is fully live and replicating before the node it
replaces is removed, the cluster never drops below its optimal node count and
the application sees no interruption - a true zero-downtime rolling upgrade of
the PostgreSQL version. When a node also carries a physical standby for high
availability, bootstrapping that standby and bringing it under Patroni folds
into the same per-node loop, so high availability is preserved, before you move
on to the next node.

In this tutorial, a three-node cluster running PostgreSQL 16 (`n1`,
`n2`, `n3`) rolls forward to PostgreSQL 18, becoming `n1b`, `n2b`, and
`n3b` in turn. `add_node` refuses a replacement node whose Spock
major.minor version is older than any existing node's, so install the
same or a newer Spock version on each replacement node. A newer one
moves the cluster to that Spock version as part of the same rollout;
otherwise move it separately, as described in [Upgrading
Spock](../../upgrading_spock.md).

!!! Warning

    Important Prerequisites and Warnings

    - Each replacement node should not be accessible to users while it
      is being added.
    - Disable automatic DDL replication on every node
      (`spock.enable_ddl_replication = off`), and do not run DDL on the
      cluster for the duration of the rollout.
    - The users must be identical on the source and the replacement
      node. Create any users on the replacement node before
      proceeding; permissions must be identical for all users on both
      the source and the replacement node.
    - Zodan validates that all users from the source node exist on the
      replacement node before proceeding. This prevents replication
      failures caused by missing user permissions.
    - All nodes in the cluster must be available to Spock for the
      duration of each add/remove step.
    - Run each `add_node` and `remove_node` call from the node being
      added or removed.
    - The `dblink` extension must be installed on the node from which
      `add_node` or `remove_node` is called.
    - On a node whose PostgreSQL build has the `output_plugin_libraries`
      parameter (the patch versions in [Checking PostgreSQL Version
      Compatibility Before Each
      Step](#checking-postgresql-version-compatibility-before-each-step)
      and later), it must list `spock_output`, or logical decoding with
      Spock fails. On an older build the parameter does not exist and
      must not be set.
    - If you use PostgreSQL's native slot sync for physical standbys, set
      `spock.use_native_failover_slots = on` on every node, including the
      PostgreSQL 16 nodes, and restart each node before the rollout.
      Spock 5 reads the setting on the subscribing node that creates a
      slot, so a PostgreSQL 16 node with it off creates its slots on a
      replacement node without the failover flag, and they never reach
      the replacement node's standby. On a node that Patroni doesn't
      manage, run
      `ALTER SYSTEM SET spock.use_native_failover_slots = on;` and then
      restart it with `pg_ctl restart`. On a node under Patroni, first
      add an `ignore_slots` entry for Spock's slots, as described in
      step 3 below, so Patroni doesn't drop them during the restart;
      then set the value with
      `patronictl -c <config> edit-config <scope> --force -p spock.use_native_failover_slots=on`
      and restart each member with
      `patronictl -c <config> restart <scope> <member> --force`, naming
      the member, since without it Patroni restarts every member of the
      scope at once.
      After each restart, confirm the setting with
      `SHOW spock.use_native_failover_slots;` on the node and on its
      standby. If a node under Patroni still shows `off`, run
      `patronictl -c <config> reload <scope> --force` and restart it
      again. If it still shows `off`, a value set elsewhere overrides
      the cluster configuration. Remove
      `spock.use_native_failover_slots` from the member's local Patroni
      configuration (`postgresql.parameters` in its YAML) and reload it
      with `patronictl -c <config> reload <scope> <member> --force`,
      because a restart alone doesn't reread the YAML, or clear an
      `ALTER SYSTEM` value with
      `ALTER SYSTEM RESET spock.use_native_failover_slots;`, then
      restart the member and check again.
      Restart one node at a time; each restart interrupts that node's
      subscriptions for about 10 seconds.
    - If a step fails partway, do not immediately retry. Confirm every
      artifact the workflow created has been removed first, as
      described in [Troubleshooting](#troubleshooting) below.
    - `add_node` allows 180 seconds for each wait for a sync event
      between nodes. If replication lag exceeds this window, the call
      raises an exception. Confirm network latency and replication lag
      are within acceptable limits before starting. The budget is set
      in `zodan.sql` itself (the `max_wait_seconds` default of
      `spock.wait_for_replication_catchup_with_dblink()` and the
      180-second waits inside `spock.add_node()`); to raise it, change
      those values in your copy of `zodan.sql` before loading it.
    - Do not remove an old node until its replacement reports
      `replicating` status.
    - Keep at least two nodes running at all times; never remove the
      second-to-last old node and the first new node in the same
      window.
    - A rolling PostgreSQL update can only move a cluster forward.
      Unlike a Spock version mismatch, Zodan does not check PostgreSQL
      version ordering itself - see [Checking PostgreSQL Version
      Compatibility Before Each
      Step](#checking-postgresql-version-compatibility-before-each-step).

!!! note

    The examples run every instance on one host and use `127.0.0.1`.
    When a node and its standby, or the nodes of the cluster, run on
    separate hosts, use addresses each host can reach in connection
    strings, `listen` and `connect_address`, and the etcd URLs, and
    point every Patroni member of a scope at the same DCS. Replace the
    `<...>` password placeholders with your own unique secrets.

## Checking PostgreSQL Version Compatibility Before Each Step

Zodan's `check_spock_version_compatibility` procedure (invoked
automatically by `add_node`) checks only the Spock extension version;
it does not check the PostgreSQL server version. Before adding
a replacement node, you can confirm its PostgreSQL patch version
number yourself against the source node. Run these queries after you prepare
the replacement node (see the next section), since they need `dblink` and a
running replacement:

```sql
SELECT * FROM dblink(
  'host=127.0.0.1 dbname=inventory port=5432 user=pgedge password=<pgedge-password>',
  'SHOW server_version_num'
) AS t(source_version int);

SELECT * FROM dblink(
  'host=127.0.0.1 dbname=inventory port=5442 user=pgedge password=<pgedge-password>',
  'SHOW server_version_num'
) AS t(replacement_version int);
```

The replacement node's `server_version_num` must be the same as or
greater than the source node's. The following table describes the
first patch version of each PostgreSQL major version that has the
`output_plugin_libraries` parameter. On those versions and later it
must list `spock_output`; on earlier ones leave it unset:

| PostgreSQL major version | Minimum patch version |
|---|---|
| 15 | 15.19 |
| 16 | 16.15 |
| 17 | 17.11 |
| 18 | 18.6 |

## Preparing a Replacement Node

Each replacement node needs its own host (or port, on a single host),
data directory, and a PostgreSQL and Spock build at the target
version, prepared before you call `add_node`. Add the pgEdge
repository to the replacement node's host and install pgEdge
Enterprise Postgres and Spock for the target version, as described in
[Installing pgEdge Enterprise
Postgres](../../getting_started.md#install-pgedge-enterprise-postgres-recommended-path).
For PostgreSQL 18 on RHEL, Rocky Linux, or AlmaLinux:

```bash
sudo dnf install -y pgedge-postgresql18-server pgedge-postgresql18-contrib pgedge-spock50_18
```

On Ubuntu or Debian:

```bash
sudo apt install -y pgedge-postgresql-18 pgedge-postgresql-18-spock50
```

In our example, the replacement node runs on its own port on the same
host as the node it replaces; `n1b` runs on port `5442`. Initialize
its data directory on the target PostgreSQL version. Run the commands in this
section as the `postgres` operating system user; the PostgreSQL 18 binaries are
in `/usr/pgsql-18/bin` on Enterprise Linux (`/usr/lib/postgresql/18/bin` on
Debian and Ubuntu), which isn't on the `PATH` by default:

```bash
/usr/pgsql-18/bin/initdb -D /path/to/data/n1b --username=postgres
```

Before starting the replacement node for the first time, edit the
`postgresql.conf` file:

- set the settings Spock requires, as in [Configuring
  Spock](../../configuring.md), using the source node's values.
- size replication origin tracking for the target version.

!!! hint

    `shared_preload_libraries` only takes effect when the server
    starts, so set it now rather than after `CREATE EXTENSION spock`
    has already run.

PostgreSQL 15 through 17 track replication origins with the
`max_replication_slots` parameter; PostgreSQL 18 and later uses the
`max_active_replication_origins` parameter. Set the parameter to the
number of subscriptions required:

```ini
port = 5442
listen_addresses = '127.0.0.1'
wal_level = logical
max_worker_processes = 20
max_replication_slots = 10
max_wal_senders = 10
shared_preload_libraries = 'spock'
track_commit_timestamp = on
output_plugin_libraries = 'pgoutput, test_decoding, spock_output'
spock.use_native_failover_slots = on

# PostgreSQL 18 and later only:
max_active_replication_origins = 10
```

Set `spock.use_native_failover_slots` to the value every other node uses,
`on` for the native slot sync path described below, whether you then manage
the standby through Patroni or by hand. The server reads it only at start, so
it must be in place before you call `add_node`.

Copy any `spock.*` settings the existing nodes use, such as the
conflict resolution settings, so the replacement behaves the same.
Without `wal_level = logical`, `add_node` cannot create the slots it
needs on the replacement, and it does not stop: it reports the failure
only as a notice, and only when called with `verb := true`.
With the default `listen_addresses` of `localhost`, the node also listens on
the IPv6 address `::1`, which the `127.0.0.1/32` entries in `pg_hba.conf` below
don't cover. Patroni's first connection can then reach `::1`, and Patroni exits
with `Exceeded retry deadline`. Setting `listen_addresses = '127.0.0.1'`
avoids that. If other hosts connect to the node, also list the address they
connect to.

Start Postgres on the replacement node's port, then connect with
`psql` to confirm the settings took effect:

```bash
/usr/pgsql-18/bin/pg_ctl -D /path/to/data/n1b -l /path/to/data/n1b/logfile start
```

```bash
psql -p 5442 -c "SHOW shared_preload_libraries;"
psql -p 5442 -c "SHOW output_plugin_libraries;"
```

Create the database and users, matching the source node exactly. `add_node`
refuses a replacement node that lacks any role the source node has, so create
every role that exists on the source node, including `replicator` if any node
already has it, even when this node won't get a standby. List the source
node's roles with `\du` in `psql` on the source node:

```bash
psql -p 5442 -c "CREATE DATABASE inventory;"
psql -p 5442 -c "CREATE USER pgedge WITH SUPERUSER PASSWORD '<pgedge-password>';"
psql -p 5442 -c "GRANT ALL ON DATABASE inventory TO pgedge;"
# Create every other role the source node has, for example:
# psql -p 5442 -c "CREATE ROLE replicator WITH REPLICATION LOGIN PASSWORD '<replicator-password>';"
```

`add_node` connects as `pgedge` to create slots and origins and to restore
object ownership, so `pgedge` must be a superuser on the replacement node, as it
is on the source node.

The version check, the `add_node` node DSNs, and `dblink` connect as `pgedge`
over TCP. Copy the source node's `pg_hba.conf` entries for `pgedge` to
`/path/to/data/n1b/pg_hba.conf`, or add an entry with the same method as the
file's other entries, such as the following:

```
host inventory pgedge 127.0.0.1/32 md5
```

Without it, those connections fail with
`no pg_hba.conf entry for host "127.0.0.1", user "pgedge", database "inventory"`.
Reload the replacement node to apply the entry:

```bash
psql -p 5442 -c "SELECT pg_reload_conf();"
```

Install the Spock extension built against the target PostgreSQL
version:

```bash
psql -p 5442 -d inventory -c "CREATE EXTENSION spock;"
psql -p 5442 -d inventory -c "CREATE EXTENSION dblink;"
```

If the node it replaces runs behind a physical standby for high
availability, decide how the replacement node's logical slots reach
its standby before adding it to the cluster. By default Spock's own
`spock_failover_slots` worker synchronizes them on every PostgreSQL
version. On PostgreSQL 17 and later you can use the server's native
`sync_replication_slots` mechanism instead by setting
`spock.use_native_failover_slots = on`; the setting takes effect only
at server start, and it must be the same on every node in the
cluster. Spock reads it on the subscribing node that creates a slot,
while `add_node` reads it on the node that hosts each slot it creates
itself, so both the old nodes and the node being added need it. The
steps below set up the native path; see
[Logical Slot Failover (HA Standby)](../../logical_slot_failover.md)
for the built-in worker. Both approaches below need a replication
role, a known superuser password, and a `pg_hba.conf` entry
permitting both to connect; set these up once, on the replacement
node, before choosing a path. If you already created `replicator` when you
created the users above, skip the `CREATE ROLE` command:

```bash
psql -p 5442 -c \
  "CREATE ROLE replicator WITH REPLICATION LOGIN PASSWORD '<replicator-password>';"
psql -p 5442 -c "ALTER ROLE postgres WITH PASSWORD '<postgres-password>';"
```

Add entries to `/path/to/data/n1b/pg_hba.conf` permitting the standby
host to open a replication connection and a connection to `inventory`,
and, if you choose the Patroni path below, a superuser connection for
Patroni's own health checks:

```
host replication replicator 127.0.0.1/32 md5
host inventory   replicator 127.0.0.1/32 md5
host all          postgres   127.0.0.1/32 md5
```

Slot synchronization connects as `replicator` to the database named in
the standby's `primary_conninfo`, so the second entry must name that
database. The native path below sets `dbname=inventory`. On the Patroni
path, Patroni writes `primary_conninfo` itself, with the database from
`postgresql.database` in its configuration (`postgres` by default), so
use that name in place of `inventory`. With only the `replication`
entry, streaming works but no slot syncs, and the standby log shows
`no pg_hba.conf entry for host "127.0.0.1", user "replicator", database "inventory"`.
The `replicator` role needs no grants beyond `CONNECT` on the database,
which `PUBLIC` has by default. A standby gets `pg_hba.conf` entries only
through its base backup, so if you add a line to the replacement node after
its standby is built, add it on the standby too. Reload the replacement node
to apply the entries:

```bash
psql -p 5442 -c "SELECT pg_reload_conf();"
```

Choose one of the following approaches:

- Manage the standby pair through Patroni, as described in step 3 of
  [Rolling the Update Across the
  Cluster](#rolling-the-update-across-the-cluster) below.
- Configure the native path by hand:

    1. Create a physical replication slot on the replacement node, for
       its future standby to stream through:

        ```sql
        SELECT pg_create_physical_replication_slot('n1b_standby_slot');
        ```

    2. Take a base backup of the replacement node into the standby's
       data directory, streaming through that slot:

        ```bash
        /usr/pgsql-18/bin/pg_basebackup -h 127.0.0.1 -p 5442 -U replicator \
          -D /path/to/data/n1b_standby -S n1b_standby_slot -X stream -P
        touch /path/to/data/n1b_standby/standby.signal
        ```

        `standby.signal` is what makes the server start as a standby;
        `pg_basebackup -R` would also write it, but it would put a
        `primary_conninfo` without `dbname` into `postgresql.auto.conf`,
        which overrides the one set in the next steps, and slot sync
        needs `dbname`.

    3. Set `synchronized_standby_slots` in the replacement node's
       `postgresql.conf`, naming that slot:

        ```ini
        synchronized_standby_slots = 'n1b_standby_slot'
        ```

       Then reload the replacement node and confirm the setting took
       effect; the second command should print `n1b_standby_slot`. Until
       the reload, the setting is empty, and subscribers can receive
       changes the standby hasn't received yet:

        ```bash
        psql -p 5442 -c "SELECT pg_reload_conf();"
        psql -p 5442 -c "SHOW synchronized_standby_slots;"
        ```

    4. On the standby itself, give it its own port (the base backup copied
       the replacement node's `port = 5442`), point it at the replacement
       node, and enable native slot sync in its `postgresql.conf`. The
       base backup already copied the replacement node's
       `spock.use_native_failover_slots = on` line; keep it:

        ```ini
        spock.use_native_failover_slots = on
        port = 5452
        sync_replication_slots = on
        primary_conninfo = 'host=127.0.0.1 port=5442 dbname=inventory user=replicator password=<replicator-password>'
        primary_slot_name = 'n1b_standby_slot'
        hot_standby_feedback = on
        ```

    5. Start the standby with the following command:

        ```bash
        /usr/pgsql-18/bin/pg_ctl -D /path/to/data/n1b_standby -l /path/to/data/n1b_standby/logfile start
        ```

       Then confirm on the replacement node that the standby is streaming
       through its slot; `active` should show `t`:

        ```sql
        SELECT slot_name, active
        FROM pg_replication_slots
        WHERE slot_name = 'n1b_standby_slot';
        ```

       Spock's slots don't exist until `add_node` runs later in this
       tutorial, so check that they reached the standby after the add, as
       described in [Verifying the Rollout](#verifying-the-rollout).

See [Logical Slot Failover (HA Standby)](../../logical_slot_failover.md)
for the full reference, including the PostgreSQL 15/16 path and
upgrading existing slots.

## Rolling the Update Across the Cluster

Repeat the following four steps once per node, moving from `n1` to
`n3` in our example. Finish all steps for one node before starting the
next.

1. Connect to the prepared replacement node and load the Zodan
   workflow:

    ```sql
    \i /path/to/zodan.sql
    ```

    !!! hint

        Both `zodan.sql` and `zodremove.sql` are located in the
        [samples/Z0DAN](https://github.com/pgEdge/spock/tree/main/samples/Z0DAN)
        directory of the [Spock GitHub](https://github.com/pgEdge/spock)
        repository.

    Then add the replacement node, sourcing it from whichever node in
    the cluster is reachable and already caught up - the node you are
    replacing is the simplest choice for the first replacement:

    ```sql
    CALL spock.add_node(
        src_node_name := 'n1',
        src_dsn := 'host=127.0.0.1 dbname=inventory port=5432 user=pgedge password=<pgedge-password>',
        new_node_name := 'n1b',
        new_node_dsn := 'host=127.0.0.1 dbname=inventory port=5442 user=pgedge password=<pgedge-password>',
        verb := true,
        new_node_location := 'Los Angeles',
        new_node_country := 'USA',
        new_node_info := '{"role": "n1-replacement", "pg_version": "18"}'::jsonb
    );
    ```

    The structure sync creates the tables on `n1b`, but not the source
    node's replication set memberships, and with DDL replication off
    nothing adds the tables to a set. Until you add them, `n1b`'s writes
    never reach the other nodes, and a later replacement node sourced
    from `n1b` gets empty tables. `spock.add_node()` does not do this
    step. Do it by hand on `n1b` right after the add, before you source
    any other node from it, matching what `spock.replication_set`,
    `spock.replication_set_table` and `spock.replication_set_seq` show on
    the source node. In this example every table in the `public` schema
    is in the `default` set:

    ```sql
    -- On n1b
    SELECT spock.repset_add_all_tables('default', ARRAY['public']);
    ```

    For any other set or membership, use `spock.repset_create()`,
    `spock.repset_add_table()` and `spock.repset_add_seq()` on `n1b`, as
    described in
    [Tutorial: Adding a Node to a Cluster with Zero Downtime](zodan_tutorial.md).

2. Confirm the replacement node is fully caught up and replicating in
   both directions before touching the node it replaces:

    ```sql
    CALL spock.show_all_subscription_status(
      'host=127.0.0.1 dbname=inventory port=5442 user=pgedge password=<pgedge-password>',
      true
    );
    ```

    Every subscription involving `n1b` should report `replicating`,
    including the subscriptions to and from `n2` and `n3` that
    `add_node` created automatically.

    A subscription reports `replicating` even when the replacement node's
    tables are in no replication set, so also compare the table
    memberships on the source node and `n1b`. The following query lists
    every entry that only one of the two nodes has, and must return no
    rows:

    ```sql
    (SELECT 'only on n1' AS side, *
     FROM dblink(
         'host=127.0.0.1 dbname=inventory port=5432 user=pgedge password=<pgedge-password>',
         'SELECT set_name, nspname, relname FROM spock.tables WHERE set_name IS NOT NULL'
     ) AS t(set_name text, nspname text, relname text)
     EXCEPT
     SELECT 'only on n1', *
     FROM dblink(
         'host=127.0.0.1 dbname=inventory port=5442 user=pgedge password=<pgedge-password>',
         'SELECT set_name, nspname, relname FROM spock.tables WHERE set_name IS NOT NULL'
     ) AS t(set_name text, nspname text, relname text))
    UNION ALL
    (SELECT 'only on n1b', *
     FROM dblink(
         'host=127.0.0.1 dbname=inventory port=5442 user=pgedge password=<pgedge-password>',
         'SELECT set_name, nspname, relname FROM spock.tables WHERE set_name IS NOT NULL'
     ) AS t(set_name text, nspname text, relname text)
     EXCEPT
     SELECT 'only on n1b', *
     FROM dblink(
         'host=127.0.0.1 dbname=inventory port=5432 user=pgedge password=<pgedge-password>',
         'SELECT set_name, nspname, relname FROM spock.tables WHERE set_name IS NOT NULL'
     ) AS t(set_name text, nspname text, relname text));
    -- Expected: no rows
    ```

3. If the node being retired runs behind a physical standby for high
   availability, build a matching standby for `n1b` and bring the pair
   under Patroni, then cut over to it. Skip this step if the cluster
   does not use physical standbys, or if you already built `n1b`'s
   standby by hand with the native path in
   [Preparing a Replacement Node](#preparing-a-replacement-node).

    Patroni and a DCS (Distributed Configuration Store) must be
    installed and reachable from `n1b` and its future standby host
    before either node can run under Patroni. This tutorial uses
    `etcd` as the DCS, the most common choice for Patroni. Install
    Patroni on both hosts:

    ```bash
    pip install "patroni[etcd3,psycopg3]"
    ```

    This installs Patroni's etcd v3 client library and a PostgreSQL driver,
    which Patroni needs, not the etcd server
    itself. If no etcd cluster already serves the rest of your Spock
    cluster's Patroni pairs, install and start one. Package name and
    installation method vary by platform; see the [etcd releases
    page](https://github.com/etcd-io/etcd/releases) if your package
    manager does not provide one. A production etcd deployment needs
    an odd number of members (3 or 5) for quorum; the following
    configures a single-member etcd suitable for this tutorial:

    ```yaml
    # /etc/etcd/etcd.yml
    name: etcd0
    data-dir: /path/to/data/etcd0
    listen-client-urls: http://127.0.0.1:2379
    advertise-client-urls: http://127.0.0.1:2379
    listen-peer-urls: http://127.0.0.1:2380
    initial-advertise-peer-urls: http://127.0.0.1:2380
    initial-cluster: etcd0=http://127.0.0.1:2380
    initial-cluster-token: n1b-etcd
    initial-cluster-state: new
    ```

    ```bash
    etcd --config-file /etc/etcd/etcd.yml
    ```

    Confirm `n1b` and its standby host can reach the DCS before
    continuing:

    ```bash
    etcdctl --endpoints=127.0.0.1:2379 endpoint health
    ```

    Bring `n1b` under Patroni as the leader of a new Patroni cluster,
    rather than letting Patroni bootstrap it from scratch - `n1b` is
    already initialized and already running with the data `add_node`
    populated. Patroni only runs its bootstrap process against an
    empty `data_dir`, so pointing it at `n1b`'s existing, populated
    directory makes Patroni adopt the running instance as the
    cluster's first member instead:

    ```yaml
    scope: n1b-cluster
    namespace: /service/
    name: n1b

    restapi:
      listen: 127.0.0.1:8541
      connect_address: 127.0.0.1:8541

    etcd3:
      hosts: 127.0.0.1:2379

    postgresql:
      listen: 127.0.0.1:5442
      connect_address: 127.0.0.1:5442
      data_dir: /path/to/data/n1b
      bin_dir: /usr/pgsql-18/bin   # /usr/lib/postgresql/18/bin on Ubuntu or Debian
      parameters:
        spock.use_native_failover_slots: on
        sync_replication_slots: on
        hot_standby_feedback: on
      callbacks:
        on_role_change: /path/to/set_synchronized_standby_slots.sh
      authentication:
        replication:
          username: replicator
          password: <replicator-password>
        superuser:
          username: postgres
          password: <postgres-password>

    bootstrap:
      dcs:
        ignore_slots:
          - type: logical
            plugin: spock_output
        postgresql:
          parameters:
            wal_level: logical
            track_commit_timestamp: on
            max_worker_processes: 20   # at least 20; use the source node's value if larger
            max_replication_slots: 10
            max_wal_senders: 10
    ```

    The `bootstrap.dcs` block matters for Spock. The example values for
    `max_worker_processes`, `max_replication_slots`, and `max_wal_senders`
    are minimums; where the source node uses larger values, use those here
    and in the standby's configuration. Patroni sets `wal_level`,
    `track_commit_timestamp`, `max_worker_processes`, `max_wal_senders`, and
    `max_replication_slots` from the cluster-wide configuration in the DCS and
    ignores the values in `postgresql.conf`; without this block it writes
    `wal_level = replica` and `track_commit_timestamp = off`, which take effect
    on the next restart and stop Spock. Patroni also drops any inactive
    replication slot it doesn't manage, including the slots `add_node` creates
    for the next replacement node; `ignore_slots` protects Spock's slots. If
    Patroni is already running, apply the same settings with the following
    command, adding any `ignore_slots` entries the cluster already has,
    because setting `ignore_slots` replaces the whole list:

    ```bash
    patronictl -c /path/to/n1b_patroni.yml edit-config n1b-cluster --force \
      -p wal_level=logical -p track_commit_timestamp=on \
      -p max_worker_processes=<source-node-value> \
      -s 'ignore_slots=[{type: logical, plugin: spock_output}]'
    ```

    `spock.use_native_failover_slots` selects the native path and
    must be the same on every node of the cluster;
    `sync_replication_slots` and `hot_standby_feedback` are the two
    settings that path needs on a standby. Set all three on both `n1b`
    and `n1b_standby` rather than only on whichever is the standby
    today, since either one can end up in that role after a
    promotion. `synchronized_standby_slots` is deliberately left out of
    `postgresql.parameters` here - it is set directly on whichever node
    is primary, by the `on_role_change` callback below, and declaring
    it as a static Patroni-managed parameter would fight that callback:
    Patroni reconciles managed parameters back to the value in its own
    configuration, which would undo the callback's update after every
    promotion.

    Start Patroni against the running instance:

    ```bash
    patroni /path/to/n1b_patroni.yml
    ```

    After Patroni adopts `n1b`, `patronictl list` shows it as pending a
    restart (for settings such as `wal_log_hints`, which `pg_rewind` needs,
    and `spock.use_native_failover_slots` if it wasn't set before the
    first start). The restart is required, not optional. Restart `n1b`
    before you source another replacement node from it:

    ```bash
    patronictl -c /path/to/n1b_patroni.yml restart n1b-cluster n1b --force
    ```

    Confirm with `SHOW spock.use_native_failover_slots;` on `n1b` that the
    setting is `on`. If it still shows `off`, run
    `patronictl -c /path/to/n1b_patroni.yml reload n1b-cluster --force` and
    restart `n1b` again. If it still shows `off`, a value set elsewhere
    overrides the cluster configuration. Set
    `spock.use_native_failover_slots` to `on`, or remove it, under
    `postgresql.parameters` in `n1b`'s local Patroni configuration and
    reload it with
    `patronictl -c /path/to/n1b_patroni.yml reload n1b-cluster n1b --force`,
    because a restart alone doesn't reread the YAML, or clear an
    `ALTER SYSTEM` value with
    `ALTER SYSTEM RESET spock.use_native_failover_slots;`, then restart
    `n1b` and check again.

    Then point a second Patroni instance at the same `scope` and DCS
    endpoint, under the member name `n1b_standby`, with an empty
    `data_dir`. Patroni finds the existing cluster in the DCS and, on
    first start, runs `pg_basebackup` itself against `n1b` to populate
    that empty directory - connecting as the `replicator` role over
    the replication connection permitted by the `pg_hba.conf` entry
    added above, using the credentials in the `authentication.replication`
    block below. No manual `pg_basebackup` step is needed on this path;
    Patroni's bootstrap process runs it for you:

    ```yaml
    scope: n1b-cluster
    namespace: /service/
    name: n1b_standby

    restapi:
      listen: 127.0.0.1:8542
      connect_address: 127.0.0.1:8542

    etcd3:
      hosts: 127.0.0.1:2379

    postgresql:
      listen: 127.0.0.1:5452
      connect_address: 127.0.0.1:5452
      data_dir: /path/to/data/n1b_standby
      bin_dir: /usr/pgsql-18/bin   # /usr/lib/postgresql/18/bin on Ubuntu or Debian
      parameters:
        spock.use_native_failover_slots: on
        sync_replication_slots: on
        hot_standby_feedback: on
      callbacks:
        on_role_change: /path/to/set_synchronized_standby_slots.sh
      authentication:
        replication:
          username: replicator
          password: <replicator-password>
        superuser:
          username: postgres
          password: <postgres-password>

    bootstrap:
      dcs:
        ignore_slots:
          - type: logical
            plugin: spock_output
        postgresql:
          parameters:
            wal_level: logical
            track_commit_timestamp: on
            max_worker_processes: 20   # at least 20; use the source node's value if larger
            max_replication_slots: 10
            max_wal_senders: 10
    ```

    ```bash
    patroni /path/to/n1b_standby_patroni.yml
    ```

    Confirm `n1b_standby` joined and is streaming before moving on:

    ```bash
    patronictl -c /path/to/n1b_patroni.yml list n1b-cluster
    ```

    Also confirm, on `n1b_standby` (`psql -p 5452`), that Spock's logical
    slots have synced before relying on the standby for failover. First list
    the `spk_` slots on `n1b` with
    `SELECT slot_name FROM pg_replication_slots WHERE slot_name LIKE 'spk_%';`;
    each of those names must appear on `n1b_standby` with `synced = t`,
    `failover = t`, and an empty `invalidation_reason`, and a name missing
    from the standby is a slot that won't survive a failover. On `n1b`
    itself, `synced` is always `f`:

    ```sql
    SELECT slot_name, synced, failover, invalidation_reason
    FROM pg_replication_slots
    WHERE slot_name LIKE 'spk_%'
      AND NOT temporary;
    ```

    A newly synced slot shows `temporary = t`, so the query leaves it out,
    for a minute or two. If a name is missing, wait a minute and rerun the
    query before you treat the slot as missing.

    `synchronized_standby_slots` names a Patroni-managed physical
    slot, and Patroni's auto-created slots are named after the member,
    not the role - the slot named `n1b_standby` only exists while
    `n1b_standby` is not the primary. The `on_role_change` callback
    named in both Patroni configurations above resets the setting on a
    future promotion to whichever member is then the standby. Patroni
    reads its local configuration only at start and on reload, so if
    you add the callback to a member that is already running, reload it
    afterwards:

    ```bash
    patronictl -c /path/to/n1b_patroni.yml reload n1b-cluster --force
    ```

    The following script, deployed on `n1b` with `SIBLING_MEMBER` set
    to `n1b_standby` and `LOCAL_PORT` set to `5442` (and on
    `n1b_standby` with them set to `n1b` and `5452`), sets
    `synchronized_standby_slots` to the other member's name whenever
    this node becomes the primary. When both members share a host, save two
    copies under different names and point each member's `on_role_change`
    at its own copy:

    ```bash
    #!/bin/bash
    # Patroni on_role_change callback.
    # Patroni invokes this script as:
    #   <script> <action> <role> <scope>
    # so the role is $2, not $1.
    # Resets synchronized_standby_slots to the sibling member's name
    # whenever Patroni promotes this node to primary.
    ROLE="$2"
    SIBLING_MEMBER="n1b_standby"
    LOCAL_PORT="5442"

    if [ "$ROLE" = "master" ] || [ "$ROLE" = "primary" ]; then
      psql -p "${LOCAL_PORT}" -U postgres -d postgres -c \
        "ALTER SYSTEM SET synchronized_standby_slots = '${SIBLING_MEMBER}';"
      psql -p "${LOCAL_PORT}" -U postgres -d postgres -c "SELECT pg_reload_conf();"
    fi
    ```

    The callback only fires on a future promotion, so set the initial
    value by hand now, on `n1b` while it is still the leader:

    ```bash
    psql -p 5442 -U postgres -d postgres -c \
      "ALTER SYSTEM SET synchronized_standby_slots = 'n1b_standby';"
    psql -p 5442 -U postgres -d postgres -c "SELECT pg_reload_conf();"
    ```

    With `n1b_standby` streaming and the callback in place on both
    nodes, cut over: repoint anything that depended on the old node's
    standby - a VIP, a DNS record, or a connection string used for
    read traffic or disaster recovery - at the new Patroni cluster.
    Leave the old node's standby running until the cutover is
    confirmed; step 4 removes the old primary, and its standby can be
    stopped once the rest of the cluster is healthy.

    A later promotion of `n1b_standby` is a separate event from this
    cutover, and needs its own plan: Spock's subscriptions on `n2` and
    `n3` connect to `n1b` using the raw `host=127.0.0.1 port=5442`
    address from the `add_node` call above, and Patroni does not
    repoint that address for them. If `n1b` is reachable only through a
    VIP or DNS record that Patroni (or `keepalived` alongside it) moves
    to whichever member is primary, point `new_node_dsn` at that stable
    address instead of a node's raw host and port when you call
    `add_node`, and no further Spock-level action is needed after a
    promotion. Without such an abstraction in front of the pair, repoint
    each subscription by hand after a promotion, from any node whose
    subscription still points at the old address:

    `node_add_interface` writes only to the local node catalog; it is
    not replicated. Run it on every node whose subscription you will
    repoint, here `n2` and `n3`, since `sub_alter_interface` looks the
    interface up locally:

    ```sql
    SELECT spock.node_add_interface('n1b', 'n1b_standby_interface',
      'host=127.0.0.1 dbname=inventory port=5452 user=pgedge password=<pgedge-password>');
    ```

    Then run `sub_alter_interface` on each of those nodes:

    ```sql
    SELECT spock.sub_alter_interface('sub_n1b_n2', 'n1b_standby_interface');
    ```

    `spock.gen_sub_name(provider_node, subscriber_node)` names each
    subscription, so `sub_n1b_n2` is the subscription on `n2` whose
    provider is `n1b`; confirm the exact names for your cluster with
    `SELECT sub_name FROM spock.subscription;` on each node before
    repointing them.

    Until you repoint a subscription, it can keep reporting `replicating`
    after a promotion, because it still decodes from the old slots on the
    demoted former primary. A `replicating` status doesn't show that a
    subscription has moved to the new primary; repoint every subscription
    regardless.

    `node_add_interface` leaves the old interface in place, and the next
    `add_node` and the checks in
    [Verifying the Rollout](#verifying-the-rollout) still contact the
    demoted node through it. After `sub_alter_interface`, drop the old
    interface on each node that ran `node_add_interface`; Spock names it
    after the node:

    ```sql
    SELECT spock.node_drop_interface('n1b', 'n1b');
    ```

    These commands change only the other nodes' catalogs. In `n1b`'s own
    catalog, `n1b` keeps its original connection string, because that is
    its local interface, and Spock has no supported way to change it.
    After a switchover or failover, work around this as follows:

    - Source any later `add_node` from a node whose pair has not switched
      over. An `add_node` sourced from `n1b` reads the old address from
      `n1b`'s catalog, tries to create a subscription on the demoted
      former primary, and fails.
    - Run the `show_all_nodes` and `show_all_subscription_status` calls in
      [Verifying the Rollout](#verifying-the-rollout) through a node whose
      pair has not switched over.
    - Never run `spock.node_drop_interface()` for `n1b` on `n1b` itself.
      On Spock 5 the call succeeds but leaves `n1b` pointing at an
      interface that no longer exists, and
      `SELECT * FROM spock.sub_show_status();` then fails with
      `node interface ... not found`.

    If every pair switches over, no such node remains, so keep at least
    one pair unswitched until you verify the rollout. A VIP or DNS
    record in `new_node_dsn`, as described above, avoids this
    limitation, because the address never changes.

    When the former primary rejoins as a standby, it keeps its old Spock
    slots, and slot synchronization then stops with
    `same name slot ... already exists on the standby`. Drop those slots on
    the rejoined node so they're synchronized again, but only after you
    repoint every subscription; until then the subscriptions still use
    them. Drop only the `spk_` slots whose names exist on the new
    primary; a logical slot created on the standby for its own use also
    shows `synced = false`, and must stay. The
    `plugin = 'spock_output'` condition also keeps any other program's slot
    that happens to share a name. In the following example, replace the list
    with the `spk_` slot names from the new primary:

    ```sql
    SELECT pg_drop_replication_slot(slot_name)
    FROM pg_replication_slots
    WHERE slot_type = 'logical' AND NOT synced
      AND plugin = 'spock_output'
      AND slot_name IN ('<slot names from the new primary>');
    ```

4. Move application traffic from `n1` to `n1b`, and confirm no new
   connections are arriving at `n1`. `remove_node` drops every
   subscription to and from `n1` at once and does not wait for
   anything, so any write on `n1` that has not reached the other nodes
   by then is lost. When `n1` takes no writes, emit a sync event on it:

    ```sql
    -- On n1
    SELECT spock.sync_event();
    ```

    Wait for it on every other node, passing the LSN it returned. The
    `result` column must come back `t`:

    ```sql
    -- On n1b, n2 and n3
    CALL spock.wait_for_sync_event(NULL, 'n1'::name, '<lsn-from-sync_event>'::pg_lsn, 600);
    ```

    Then load the removal workflow on the node being retired, and
    remove it from the cluster:

    ```sql
    \i /path/to/zodremove.sql
    ```

    ```sql
    CALL spock.remove_node(
      'n1',
      'host=127.0.0.1 dbname=inventory port=5432 user=pgedge password=<pgedge-password>',
      true
    );
    ```

    `remove_node` does not delete the retired node's database, data
    directory, or logs; stop the instance and reclaim its resources
    once you confirm the rest of the cluster is healthy.

With `n1` replaced by `n1b`, repeat steps 1 through 4 for `n2` and
`n3`, sourcing each new node from any node already in the cluster -
old or new - that runs a PostgreSQL version no newer than the
replacement node itself. After a switchover or failover, source it from a
node whose pair has not switched over, as described in step 3.

## Re-enabling DDL Replication

Once every node is replaced, turn automatic DDL replication back on,
on every node, as in [Upgrading Spock](../../upgrading_spock.md):

```sql
ALTER SYSTEM SET spock.enable_ddl_replication = on;
SELECT pg_reload_conf();
```

`ALTER SYSTEM` isn't copied to physical standbys, and a standby built from a
base backup has the primary's earlier `postgresql.auto.conf`, which can still
hold `spock.enable_ddl_replication = off`. That file overrides the setting in
the Patroni configuration, so run the same `ALTER SYSTEM` command on each
standby too, and confirm the effective value with
`SHOW spock.enable_ddl_replication;`. For a Patroni pair, you can also set it
in the cluster configuration:

```bash
patronictl -c /path/to/n1b_patroni.yml edit-config n1b-cluster --force \
  -p spock.enable_ddl_replication=on
```

DDL replication replicates schema changes, but a table created after you turn
it back on joins a replication set only when `spock.include_ddl_repset` is
`on` (the default is `off`). Otherwise, the table's rows don't replicate until
you add it to a replication set with `spock.repset_add_table()`.

## Verifying the Rollout

After replacing each node, confirm the whole cluster runs the
target PostgreSQL version and reports a clean replication topology:

```sql
SELECT * FROM dblink(
  'host=127.0.0.1 dbname=inventory port=5442 user=pgedge password=<pgedge-password>',
  'SHOW server_version'
) AS t(pg_version text);

CALL spock.show_all_nodes(
  'host=127.0.0.1 dbname=inventory port=5442 user=pgedge password=<pgedge-password>',
  true
);

CALL spock.show_all_subscription_status(
  'host=127.0.0.1 dbname=inventory port=5442 user=pgedge password=<pgedge-password>',
  true
);
```

Run the `dblink` query once per node, changing the port. If a Patroni
switchover has moved a node's primary role, use the port of that pair's
current leader, as `patronictl list` shows it, in the `dblink` query. Run
`show_all_nodes` and `show_all_subscription_status` through a node whose
pair has not switched over. A switched-over node's own catalog still holds
its original address, as described in step 3, so through that node those
calls show the old address and can report its subscriptions as `down`.
If every pair has switched over without a VIP or DNS record in front of
it, no node is left to run these calls through, so keep at least one pair
unswitched until the rollout is verified.
`show_all_nodes` lists the nodes; `show_all_subscription_status` reports
each subscription's status.

The following table describes what to check in the output before
considering the rollout complete:

| Field | What to confirm |
|---|---|
| PostgreSQL version | Every node reports the target version. |
| Node name | Only `n1b`, `n2b`, and `n3b` remain; no old node is listed. |
| Subscription status | Every subscription between every pair of nodes reports `replicating`. |

If a replacement node has a physical standby, also confirm that Spock's
slots reached the standby. On the replacement node, list its Spock slots:

```sql
SELECT slot_name FROM pg_replication_slots WHERE slot_name LIKE 'spk_%';
```

Then run the following query on the standby. Every name from the
replacement node must appear with `synced = t`, `failover = t`, and an
empty `invalidation_reason`; a missing name is a slot that won't survive
a failover:

```sql
SELECT slot_name, synced, failover, invalidation_reason
FROM pg_replication_slots
WHERE slot_name LIKE 'spk_%'
  AND NOT temporary;
```

A newly synced slot shows `temporary = t` for a minute or two, and the query
leaves it out until then. If a name is missing, wait a minute and rerun
the query before you treat the slot as missing.

## Troubleshooting

- **`add_node` fails with `cannot synchronize structure from provider
  running PostgreSQL`, or the replacement node's apply worker exits
  with `cannot synchronize structure from upstream server version`.**
  The replacement node's `pg_dump` cannot dump from a PostgreSQL
  version newer than itself. The node named as the source runs a newer
  PostgreSQL major version than the replacement node. Rebuild the
  replacement node on an equal or newer PostgreSQL major version, or
  source it from a different node that is not newer than the
  replacement, and retry.

- **Logical decoding fails with `library "spock_output" may not be
  used as an output plugin`.** The node's build has the
  `output_plugin_libraries` parameter and it does not list
  `spock_output`. Add it to `postgresql.conf` and run
  `SELECT pg_reload_conf();`; no restart is needed. Do not set the
  parameter on a build that does not have it: an unrecognized
  parameter stops the server from starting.

- **`add_node` reports that it could not create a replication slot.**
  Check `wal_level = logical` and `max_replication_slots` on the
  replacement node. `add_node` reports a failed slot creation only as
  a notice, only with `verb := true`, and carries on; the
  subscriptions it then creates do not replicate.

- **`add_node` times out waiting for a sync event on a large database.** Raise
  the wait budget in your copy of `zodan.sql`, as described under the
  prerequisites above. A timeout can leave subscriptions and slots behind, so
  clean up as described in the next entry, which also reloads `zodan.sql`,
  before calling `add_node` again.

- **A step fails partway through `add_node`.** If `add_node` failed after
  printing `Presenting final cluster state`, with `entered terminal state down
  while waiting for replication to become active`, see the next entry first;
  the node may be complete. Otherwise, do not retry immediately. Source
  `zodremove.sql` and call `spock.remove_node()` on the partially added node
  first, to clear any subscriptions and slots it created. If `remove_node`
  fails with `local spock node not found`, the add stopped before it created
  the node, and if it fails with `Cannot remove the last node from cluster`,
  the add stopped before it created any subscription; in either case skip the
  call and continue with the checks below. `remove_node` doesn't stop when it
  can't drop a subscription on an existing node, so check each existing node
  with `SELECT sub_name FROM spock.subscription;` and drop any subscription
  from the replacement node, such as `sub_n1b_n1`, with `spock.sub_drop()`.
  `remove_node` also can't find a slot that `add_node` created on an existing
  node before it created the matching subscription, so check each existing
  node, and each existing node's standby, for a leftover slot named for the
  replacement node, such as `spk_inventory_n1_sub_n1_n1b`, and drop it with
  `pg_drop_replication_slot()`. You can drop a slot on a standby only if it
  shows `synced = f` there. Dropping a slot with `synced = t` fails with
  `ERROR: cannot drop replication slot` and `DETAIL: This replication slot is
  being synchronized from the primary server.`, or, while the slot sync worker
  holds the slot, with `replication slot "..." is active for PID <pid>`, so
  drop it on the primary instead. Slot synchronization removes the standby's
  copy within about 30 seconds; check that it's gone. Then, connected over the
  local socket to the `postgres` database on the replacement node (for example,
  `psql -p 5442 -d postgres`, with no `-h`) (PostgreSQL can't drop the database
  a session is connected to), run `DROP DATABASE inventory WITH (FORCE);` and
  `CREATE DATABASE inventory;`, because `add_node` refuses a database that
  already holds the tables an earlier attempt restored. Connect to `inventory`,
  run `CREATE EXTENSION spock;` and `CREATE EXTENSION dblink;`, load
  `zodan.sql` again, and then retry the add.

- **`add_node` fails after printing `Presenting final cluster state`, with an
  error such as `Subscription sub_n1b_n2 entered terminal state down while
  waiting for replication to become active`.** Under write load, a new
  subscription's first sync can fail when an apply worker on the replacement
  node resumes too early. The log of the existing node that holds the
  subscription (`n2` for `sub_n1b_n2`) then shows `apply worker on the origin
  committed at ..., past the snapshot at ...` with the hint `Increase
  spock.pause_timeout on the origin and retry.`; here the origin is the
  replacement node. Spock retries the sync on its own every few seconds, and a
  retry can fail the same way once or twice before one succeeds; that is normal
  and needs no action. Wait about 30 seconds, then rerun the status check from
  step 2. If every subscription reports `replicating` and the replacement
  node's data matches the source node's, the add succeeded, so do not remove
  the node; add its tables to the replication sets as described in step 1 and
  continue with step 2. Under live load, compare only rows written more than a
  minute ago (in tables with a column that records when each row was written),
  or pause the load for a few seconds while you compare. Raising
  `spock.pause_timeout` on the replacement node before you call `add_node` may
  make this failure less frequent, but it does not prevent it.

For more information, review the following resources:

- [Modifying a Cluster with Zodan](index.md)
- [Using Zodan Scripts and Workflows](zodan_readme.md)
- [Tutorial: Adding a Node to a Cluster with Zero Downtime](zodan_tutorial.md)
- [Logical Slot Failover (HA Standby)](../../logical_slot_failover.md)
