# Tutorial: Upgrading the Postgres Version In Place with pg_upgrade

If your database is too large for your system's free storage to hold
a second full copy, you can upgrade the node's existing data directory
in place with `pg_upgrade`.

`pg_upgrade` migrates a node's existing data directory to a new
PostgreSQL major version in place. Run with `--link`, it hard-links
the new cluster's files to the old cluster's rather than copying them.
This avoids doubling storage: the new data directory shares disk
blocks with the old one instead of duplicating them.

The trade-off is downtime for that one node. Unlike the rolling
replacement strategy, there is no freshly built node standing by to
take over its traffic while it upgrades - the node goes down, runs
`pg_upgrade`, and comes back up on the new version before it rejoins
the cluster. The upgrade is zero-downtime for the application only
because the other nodes in the cluster keep serving traffic during
that window; it is not zero-downtime for the node itself.

This tutorial upgrades a three-node cluster (`n1`, `n2`, `n3`) running
PostgreSQL 16 to PostgreSQL 18, one node at a time, without a second full copy
of any node's data. `pg_upgrade` still needs a new, empty data directory for
each node, but in link mode it holds hard links to the old files rather than
copies of them. When a node also carries a physical standby for high
availability, rebuilding that standby and bringing it under Patroni folds into
the same per-node loop, so high availability is preserved before you move on to
the next node.

## Prerequisites and Warnings

!!! Warning

    Important Prerequisites and Warnings

    - The cluster needs at least three nodes. With one node down for
      its upgrade, at least two others must remain available to serve
      the application.
    - Your load balancer, connection pooler, or application must be
      able to stop routing traffic to a node before it goes down for
      upgrade, and resume routing to it afterward. There is no
      replacement node to absorb that traffic automatically.
    - Disable automatic DDL replication on every node
      (`spock.enable_ddl_replication = off`), and do not run DDL on the
      cluster for the duration of the rollout.
    - `pg_upgrade --link` requires the old and new data directories to
      be on the same filesystem, so that hard links are possible. On a
      filesystem without hard links, or with the directories on
      separate volumes, `pg_upgrade` stops with `could not create hard
      link between old and new data directories`; it does not fall back
      to copying.
    - `--link` mode ties the old and new clusters' data files
      together. After you start the new cluster, you cannot go back to
      running the old one; treat the old `postgresql.conf`,
      `pg_hba.conf`, and any other node-specific configuration as
      reference material to port forward, not something you can
      revert to.
    - `pg_upgrade` does not carry Spock's replication origins over, on
      any PostgreSQL version. This procedure records them before the
      upgrade and restores them afterwards (steps 3 and 19), and drops
      and recreates the other nodes' subscriptions to the node without
      copying data (steps 3 and 20).
    - On every node that already runs under Patroni, protect Spock's slots
      before you start, whatever the Patroni version. Patroni drops inactive
      replication slots it doesn't manage, and it leaves alone only slots
      created with the failover flag, which PostgreSQL 16 doesn't have; so
      Patroni drops a Spock slot whenever it is inactive, even briefly, such
      as during a plain restart or while a node is down for its upgrade.
      Add an `ignore_slots` entry for Spock's slots, keeping any entries
      the cluster already has, because setting `ignore_slots` replaces the
      whole list:
      `patronictl -c <config> edit-config <scope> --force -s 'ignore_slots=[{type: logical, plugin: spock_output}]'`.
    - If any node has a physical standby, set
      `spock.use_native_failover_slots = on` on every node, including the
      PostgreSQL 16 nodes, and restart each node before the rollout, once
      the `ignore_slots` entry is in place. Spock 5 reads the setting on
      the subscribing node that creates a slot, so a PostgreSQL 16 node
      with it off creates its slots on an upgraded node without the
      failover flag, and they never reach that node's standby. On a node
      under Patroni, set it with
      `patronictl -c <config> edit-config <scope> --force -p spock.use_native_failover_slots=on`
      and restart each member with
      `patronictl -c <config> restart <scope> <member> --force`, naming
      the member, since without it Patroni restarts every member of the
      scope at once; on any other node, run
      `ALTER SYSTEM SET spock.use_native_failover_slots = on;` and
      restart PostgreSQL. `ALTER SYSTEM` is not replicated, so on a
      standby that isn't under Patroni, run the same command on the
      standby too (it works on a hot standby) and restart it.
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
    - While a node is down, the other nodes keep WAL for their
      subscriptions to it. If `max_slot_wal_keep_size` is set, make
      sure it allows for the whole upgrade window, or those slots can
      be invalidated and the node will need a full rebuild.
    - `spock.show_all_subscription_status()` and `spock.show_all_nodes()`
      are Zodan procedures. Load `zodan.sql` from the Spock
      distribution, which needs the `dblink` extension, on the node you
      run them from.
    - Run `pg_upgrade --check` against the node before running the
      real upgrade, and resolve everything it reports.
    - A node's physical standby cannot continue streaming once the
      node's major version changes; the standby must be rebuilt from
      the upgraded node, not upgraded in place alongside it.

!!! note

    The examples run every instance on one host and use `127.0.0.1`.
    When a node and its standby, or the nodes of the cluster, run on
    separate hosts, use addresses each host can reach in connection
    strings, `listen` and `connect_address`, and the etcd URLs, and
    point every Patroni member of a scope at the same DCS. Replace the
    `<...>` password placeholders with your own unique secrets.

## Upgrading the Cluster with pg_upgrade

Repeat the following steps once per node, moving from `n1` to `n3` in
our example. Finish all steps for one node before starting the next.

1. Drain traffic from the node being upgraded at the load balancer,
   pooler, or application layer, and confirm no new connections are
   arriving at it.

2. Make sure every other node has applied everything `n1` committed,
   and record the other nodes' subscriptions to it. With traffic
   drained, emit a sync event on `n1`:

    ```sql
    -- On n1
    SELECT spock.sync_event();
    ```

    Wait for it on every other node, passing the LSN it returned. The
    `result` column must come back `t`:

    ```sql
    -- On n2, then on n3
    CALL spock.wait_for_sync_event(NULL, 'n1'::name, '<lsn-from-sync_event>'::pg_lsn, 600);
    ```

    Then confirm on `n1` that every slot has confirmed past that LSN;
    this query must return no rows:

    ```sql
    -- On n1
    SELECT slot_name, confirmed_flush_lsn
    FROM pg_replication_slots
    WHERE slot_type = 'logical'
      AND (confirmed_flush_lsn IS NULL
           OR confirmed_flush_lsn < '<lsn-from-sync_event>'::pg_lsn);
    ```

    A physical slot, such as the one a standby streams through, always
    has a `NULL` `confirmed_flush_lsn`, which is why the query is
    limited to logical slots.

    Record, on every other node, the definition of its
    subscription to `n1`, so you can recreate it unchanged in step 20:

    ```sql
    -- On n2 (sub_n1_n2), then on n3 (sub_n1_n3)
    SELECT sub_name,
           coalesce(sub_replication_sets, '{}') AS sub_replication_sets,
           coalesce(sub_forward_origins, '{}') AS sub_forward_origins,
           sub_apply_delay, sub_force_text_transfer,
           coalesce(sub_skip_schema, '{}') AS sub_skip_schema
    FROM spock.subscription
    WHERE sub_name = '<subscription-to-n1-on-this-node>';
    ```

    `spock.gen_sub_name(provider_node, subscriber_node)` names each
    subscription, so `sub_n1_n2` is the subscription on `n2` whose
    provider is `n1`. Confirm the names for your cluster with
    `SELECT sub_name FROM spock.subscription;` on each node.

3. Disable `n1`'s own subscriptions, so it stops applying, and wait
   until `SELECT * FROM spock.sub_show_status();` on `n1` shows every
   one as `disabled`. First, wait until every table has finished its
   initial sync; run this query until it returns no rows:

    ```sql
    -- On n1
    SELECT * FROM spock.local_sync_status WHERE sync_status <> 'r';
    ```

    Then disable the subscriptions:

    ```sql
    -- On n1, once per subscription
    SELECT spock.sub_disable('sub_n2_n1');
    SELECT spock.sub_disable('sub_n3_n1');
    ```

    A subscription still in its initial sync keeps showing
    `initializing` after `sub_disable` until the copy in progress
    finishes, which can take several seconds, and its worker can still
    advance the origin until then.

    `pg_upgrade` does not carry Spock's replication origins over, so
    record where each of `n1`'s subscriptions has applied up to. Record
    them only once every subscription shows `disabled`; until then they
    keep applying, and restoring an earlier position in step 19 would
    apply some changes twice. Every row must show an LSN; a `NULL` means
    a subscription with no origin, which you must resolve before
    upgrading:

    ```sql
    -- On n1
    SELECT s.sub_name, s.sub_slot_name, o.remote_lsn
    FROM spock.subscription s
    LEFT JOIN pg_replication_origin_status o
           ON o.external_id = s.sub_slot_name;
    ```

    While `n1` is still running, drop every other node's subscription
    to it. `sub_drop` removes the subscription's slot on `n1` only
    when it can reach `n1`; a subscription dropped later leaves its slot
    behind on `n1`. No data is lost, because step 2 confirmed that every
    node had applied all of `n1`'s changes:

    ```sql
    -- On n2, then the matching subscription on n3
    SELECT spock.sub_drop('sub_n1_n2');
    ```

    If this node already runs under Patroni, pause it so that
    manually stopping PostgreSQL below does not trigger an automatic
    restart - Patroni's own documentation names major-version upgrades
    as the intended use case for this mode. `--wait` returns only once
    every member has seen the pause, so the stop below cannot race it:

    ```bash
    patronictl -c /path/to/n1_patroni.yml pause --wait n1-cluster
    ```

    Record the Spock version the node runs; step 4 needs it, and the
    server cannot answer once it is down:

    ```sql
    -- On n1, in the inventory database
    SELECT extversion FROM pg_extension WHERE extname = 'spock';
    ```

    Then stop PostgreSQL on the node:

    ```bash
    /path/to/pg16/bin/pg_ctl -D /path/to/data/n1 stop
    ```

4. Install the target PostgreSQL version and Spock on the host,
   alongside the existing installation; see [Installing pgEdge
   Enterprise Postgres](../getting_started.md#install-pgedge-enterprise-postgres-recommended-path).
   For PostgreSQL 18 on RHEL, Rocky Linux, or AlmaLinux:

    ```bash
    sudo dnf install -y pgedge-postgresql18-server pgedge-postgresql18-contrib pgedge-spock50_18
    ```

    On Ubuntu or Debian:

    ```bash
    sudo apt install -y pgedge-postgresql-18 pgedge-postgresql-18-spock50
    ```

    `pg_upgrade` recreates the Spock extension in the new cluster at
    the version you recorded in step 3, and the new server loads the
    Spock library installed for the target PostgreSQL version. Install
    that same Spock version for the target version. If the only
    package for the target version carries a newer Spock, run
    `ALTER EXTENSION spock UPDATE;` in every database where Spock is
    installed once the node is up in step 8, before step 19. The other
    nodes keep their version until their own turn, so the cluster runs
    mixed Spock versions while the rollout is in progress, as it does
    in the node-by-node procedure in [Upgrading
    Spock](../upgrading_spock.md). Finish the rollout on every node
    before adding a node with Zodan: `add_node` requires the new
    node's Spock major.minor version to be the same as or newer than
    every existing node's.

5. Initialize a new data directory on the target PostgreSQL version.
   `pg_upgrade` migrates data into an already-initialized cluster; it
   does not create one. On a PostgreSQL 16 or later target,
   `pg_upgrade` copies the old cluster's encoding and locale settings
   into the new cluster itself, so `initdb` needs no encoding or locale
   option. The data checksum setting is not copied and must match the
   old cluster, or `pg_upgrade` stops. Read it from the stopped data
   directory with the PostgreSQL 16 `pg_controldata`; a newer version
   prints a CRC warning against the old directory:

    ```bash
    /path/to/pg16/bin/pg_controldata /path/to/data/n1 | grep "checksum version"
    ```

    If the checksum version is `1`, enable checksums:

    ```bash
    /path/to/pg18/bin/initdb -D /path/to/data/n1_new --data-checksums
    ```

    If it is `0`, disable them explicitly. PostgreSQL 18 `initdb`
    enables checksums by default, so leaving the option out does not
    match a cluster without them:

    ```bash
    /path/to/pg18/bin/initdb -D /path/to/data/n1_new --no-data-checksums
    ```

    `initdb` names the new cluster's install superuser after the
    operating system user that runs it, and `pg_upgrade` requires it to
    match the old cluster's, or it stops with `database user "<name>" is
    not the install user`. If the old cluster was created under a
    different superuser name, for example by Patroni's
    `authentication.superuser` setting, add `-U <that-superuser>` to the
    `initdb` command here and to both `pg_upgrade` commands in step 6.

    `pg_upgrade` does not carry configuration files forward; the new
    data directory has only the defaults `initdb` wrote. Configure it
    now, before step 6: `pg_upgrade --check` reads `wal_level`,
    `max_replication_slots` and `output_plugin_libraries` from the new
    cluster, and fails if they cannot hold the old cluster's logical
    slots when the old cluster is PostgreSQL 17 or later. Step 6
    copies `pg_hba.conf` after the upgrade.

    Add the Spock settings to the new data directory's
    `postgresql.conf`, using the old node's values where they are
    larger. `max_replication_slots` must be at least the number of
    logical slots on the old node:

    ```ini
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

    Set `spock.use_native_failover_slots` to the value every other node
    uses, `on` if any node has a physical standby, as described in the
    prerequisites. The server reads it only at start, so the node
    starts with it in step 8.

    `output_plugin_libraries` exists only from the patch versions in
    the table below. Set it only if the new binaries have it: on an
    older patch version the server does not recognize the parameter and
    will not start. Check with
    `SELECT current_setting('output_plugin_libraries', true);`, which
    returns NULL when the parameter does not exist. The following
    table describes the first patch version of each major version that
    has it:

    | PostgreSQL major version | Minimum patch version |
    |---|---|
    | 15 | 15.19 |
    | 16 | 16.15 |
    | 17 | 17.11 |
    | 18 | 18.6 |

6. Run `pg_upgrade --check` first, against the target version's
   binaries, to confirm there are no blocking issues:

    ```bash
    /path/to/pg18/bin/pg_upgrade \
      --old-datadir /path/to/data/n1 \
      --new-datadir /path/to/data/n1_new \
      --old-bindir /path/to/pg16/bin \
      --new-bindir /path/to/pg18/bin \
      --link --check
    ```

    Pass `--link` to the check too, so it also confirms hard links
    work between the two directories.

    Then run the upgrade itself, adding `--link` to hard-link the
    data files instead of copying them:

    ```bash
    /path/to/pg18/bin/pg_upgrade \
      --old-datadir /path/to/data/n1 \
      --new-datadir /path/to/data/n1_new \
      --old-bindir /path/to/pg16/bin \
      --new-bindir /path/to/pg18/bin \
      --link
    ```

    If either command fails, stop here and don't start the new cluster
    until you resolve the error.

    Once the upgrade succeeds, copy `pg_hba.conf` as-is, since
    authentication rules do not change with the PostgreSQL version. If
    it uses `map=`, also copy `pg_ident.conf`, as the second command
    does:

    ```bash
    cp /path/to/data/n1/pg_hba.conf /path/to/data/n1_new/pg_hba.conf
    cp /path/to/data/n1/pg_ident.conf /path/to/data/n1_new/pg_ident.conf
    ```

    Don't copy them before the upgrade. `pg_upgrade` connects to the
    new cluster as its install user, which has no password, so if the
    old rules require a password for local connections, `pg_upgrade`
    fails with
    `FATAL:  password authentication failed for user "postgres"`, and
    the server log shows
    `DETAIL:  User "postgres" has no password assigned.`

7. Port any other settings the node needs from the old
   `postgresql.conf` (memory, logging, connection limits and similar)
   to the new one before you start it. Do the same for the old
   `postgresql.auto.conf`, which holds everything set with
   `ALTER SYSTEM`, and for any file the old configuration pulls in
   with `include`; `pg_upgrade` carries none of them over. Review each
   setting against the target version's documentation rather than
   copying the files whole, since parameters are renamed or removed
   between major versions.

8. Start PostgreSQL on the new version:

    ```bash
    /path/to/pg18/bin/pg_ctl -D /path/to/data/n1_new -o "-p 5432" \
      -l /path/to/n1_new.log start
    ```

9. If this node runs behind a physical standby for high availability,
   stop it now - physical replication cannot continue once the
   primary's major version changes. Skip steps 9 through 18 if the
   node does not use a physical standby.

    ```bash
    /path/to/pg16/bin/pg_ctl -D /path/to/data/n1_standby stop
    ```

10. Install the target PostgreSQL version on the standby's host,
    alongside its existing installation, the same way you did for the
    primary in step 4.

    ### Updating Patroni to use the Upgraded Instance

11. If this standby pair already runs under Patroni, you can reuse
    this node's own existing Patroni cluster and the DCS (Distributed
    Configuration Store) behind it, rather than standing up either
    from scratch.

    **Optional:** if this is the first time this node and its standby
    are being brought under Patroni, install Patroni and a DCS on both
    hosts first. This tutorial uses `etcd` as the DCS, the most common
    choice for Patroni:

    ```bash
    pip install patroni[etcd]
    ```

    This installs Patroni's etcd client library, not the etcd server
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
    initial-cluster-token: n1-etcd
    initial-cluster-state: new
    ```

    ```bash
    etcd --config-file /etc/etcd/etcd.yml
    ```

    Confirm both hosts can reach the DCS before continuing, whether it
    is freshly started or already serving this pair:

    ```bash
    etcdctl --endpoints=127.0.0.1:2379 endpoint health
    ```

12. Point this node's Patroni configuration at the upgraded instance.
    The configurations below use PostgreSQL's native slot sync, which
    Spock uses only with `spock.use_native_failover_slots = on`; the
    setting takes effect at server start and must be the same on every
    node in the cluster. Without it, Spock's own `spock_failover_slots`
    worker synchronizes the slots instead, on every PostgreSQL version;
    see [Logical Slot Failover (HA Standby)](../logical_slot_failover.md).
    If this is the first time the node is being brought under Patroni,
    write a new config for it as the leader of a new Patroni cluster,
    rather than letting Patroni bootstrap it from scratch - the data
    directory is already initialized and already running the data
    `pg_upgrade` produced, and Patroni only runs its bootstrap process
    against an empty `data_dir`; pointing it at the existing, populated
    directory makes Patroni adopt the running instance as the
    cluster's first member instead. If the node was already under
    Patroni before this upgrade, update its existing config instead of
    writing a new file. Change `data_dir` and `bin_dir` to the values
    below, and add every other key below that it lacks; a PostgreSQL
    16-era config has none of the `parameters` entries
    (`spock.use_native_failover_slots`, `sync_replication_slots`, and
    `hot_standby_feedback`), the `on_role_change` callback, the
    `pgpass` file, or the Spock `ignore_slots` entry, and steps 15 and 16
    need them. Where the config already has one of these keys, set it to
    the value shown; an existing `off` stays `off` otherwise, and slot
    synchronization requires both `sync_replication_slots` and
    `hot_standby_feedback` to be `on`. Keep the rest of the existing
    configuration.

    `pg_upgrade` preserves roles and their passwords, and step 6 above
    already copied `pg_hba.conf` forward, so a `replicator` role and its
    `replication` entry from an existing standby still work for
    streaming. Slot synchronization also connects as `replicator` to the
    database named in the standby's `primary_conninfo`. Patroni writes
    that setting with the database from `postgresql.database` in its
    configuration (`postgres` by default). With only the `replication`
    entry, streaming works but no slot syncs, and the standby log shows a
    `no pg_hba.conf entry for host` error for the `replicator` user and
    that database. Add an entry for that database to `n1`'s
    `pg_hba.conf`, with the same method and address as the existing
    `replication` entry; for example:

    ```
    host postgres replicator 127.0.0.1/32 scram-sha-256
    ```

    Then reload `n1`:

    ```bash
    psql -p 5432 -U postgres -d postgres -c "SELECT pg_reload_conf();"
    ```

    The `replicator` role needs no grants beyond `CONNECT` on the
    database, which `PUBLIC` has by default.

    If `n1`'s Patroni configuration sets `postgresql.pg_hba`, Patroni
    rebuilds `pg_hba.conf` from that list when it adopts the node in
    step 13 and on every reload, dropping lines added by hand. Add this
    line, and any other new line, to `postgresql.pg_hba` in both
    members' configurations instead. If Patroni is already running,
    reload it to apply the change:

    ```bash
    patronictl -c /path/to/n1_patroni.yml reload n1-cluster --force
    ```

    A standby gets `pg_hba.conf` entries only through its base backup.
    If you add a line to `n1` after `n1_standby` is built, add it on
    `n1_standby` too.

    Patroni connects over TCP to the `postgresql.listen` address as the
    superuser that `authentication.superuser` names, to the `postgres`
    database, so `n1`'s `pg_hba.conf` needs an entry for it, with the
    same method as the file's other entries; for example:

    ```
    host all postgres 127.0.0.1/32 scram-sha-256
    ```

    Without it, Patroni exits with
    `no pg_hba.conf entry for host "127.0.0.1", user "postgres", database "postgres"`,
    and the cluster stays uninitialized. The `on_role_change` callback
    and the `psql -U` commands in steps 16 and 17 connect through the
    local socket, so the superuser also needs a `local` entry. Reload
    `n1` after adding the entries, as above.

    **Optional:** set a password on the superuser that the
    `authentication.superuser` block below names (`postgres` in this
    example) only if one is not already set. If no such role exists on
    the node, name an existing superuser in that block instead, and use
    its name in the following command:

    ```bash
    psql -p 5432 -U postgres -d postgres -c "ALTER ROLE postgres WITH PASSWORD '<postgres-password>';"
    ```

    ```yaml
    scope: n1-cluster
    namespace: /service/
    name: n1

    restapi:
      listen: 127.0.0.1:8541
      connect_address: 127.0.0.1:8541

    etcd3:
      hosts: 127.0.0.1:2379

    postgresql:
      listen: 127.0.0.1:5432
      connect_address: 127.0.0.1:5432
      data_dir: /path/to/data/n1_new
      bin_dir: /usr/pgsql-18/bin   # /usr/lib/postgresql/18/bin on Ubuntu or Debian
      pgpass: /path/to/n1.pgpass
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
            max_connections: 100   # use the source node's value
    ```

    The `bootstrap.dcs` block matters for Spock. The example values for
    `max_worker_processes`, `max_replication_slots`, and `max_wal_senders`
    are minimums; where the source node uses larger values, use those here
    and in the standby's configuration. Patroni sets `wal_level`,
    `track_commit_timestamp`, `max_worker_processes`, `max_wal_senders`, and
    `max_replication_slots` from the cluster-wide configuration in the DCS and
    ignores the values in `postgresql.conf`; without this block it writes
    `wal_level = replica` and `track_commit_timestamp = off`, which take effect
    on the next restart and stop Spock, and the new standby fails to start.
    Patroni also controls `max_connections`, `max_locks_per_transaction`,
    `max_prepared_transactions`, and `wal_keep_size`, falling back to its own
    defaults (`max_connections = 100`). It applies `wal_keep_size` as soon as
    it adopts the node, and the others at the next restart, so set each one
    the source node changed to the source node's value; a hot standby can't
    start with a lower `max_connections` than its primary's.
    `ignore_slots` stops Patroni from dropping Spock's slots. If Patroni is
    already running, apply the same settings with
    `patronictl -c /path/to/n1_patroni.yml edit-config n1-cluster --force -p wal_level=logical -p track_commit_timestamp=on -p max_worker_processes=<source-node-value> -p max_connections=<source-node-value> -s 'ignore_slots=[{type: logical, plugin: spock_output}]'`,
    including any `ignore_slots` entries the cluster already has.
    Set `max_worker_processes` to the source node's value; 20 is the minimum.
    When both members run on one host, give each its own `pgpass` file, as
    above; otherwise they overwrite the shared default file.

13. If the node was already under Patroni, its DCS still records the
    old cluster's system identifier, and `pg_upgrade` gave the
    upgraded cluster a new one. Patroni refuses to manage a data
    directory whose system identifier does not match, so the old
    cluster state has to go before Patroni can adopt the upgraded
    instance. Stop the Patroni process on both `n1` and `n1_standby`,
    then remove the scope's state from the DCS. `patronictl remove`
    asks for the cluster name, then `Yes I am aware`, and, if the leader key
    hasn't expired yet (within `ttl`, 30 seconds by default, of stopping
    Patroni), the leader's name (`n1`):

    ```bash
    patronictl -c /path/to/n1_patroni.yml remove n1-cluster
    ```

    This deletes only the DCS keys for `n1-cluster`, not any data
    directory. It also deletes the scope's dynamic configuration, which
    ends the pause from step 3 and drops any settings you applied with
    `patronictl edit-config`; record those first with
    `patronictl -c /path/to/n1_patroni.yml show-config n1-cluster` and
    apply them again once Patroni is running, leaving out the
    `pause: true` from step 3, or the scope is paused again.

    Whether the node was already under Patroni or is being brought
    under it for the first time, start Patroni on `n1` with the
    configuration from step 12. With no cluster state in the DCS and
    PostgreSQL already running on a populated `data_dir`, Patroni
    adopts the running instance as the leader rather than
    bootstrapping a new one:

    ```bash
    patroni /path/to/n1_patroni.yml
    ```

    After Patroni adopts `n1`, `patronictl list` can show it as pending a
    restart. The restart is required, not optional. When
    `spock.use_native_failover_slots` is among the pending settings, the
    slots `n1` creates on other nodes lack the failover flag until it
    restarts. Restart `n1` before step 20:

    ```bash
    patronictl -c /path/to/n1_patroni.yml restart n1-cluster n1 --force
    ```

    Confirm with `SHOW spock.use_native_failover_slots;` on `n1` that the
    setting is `on`. If it still shows `off`, run
    `patronictl -c /path/to/n1_patroni.yml reload n1-cluster --force` and
    restart `n1` again. If it still shows `off`, a value set elsewhere
    overrides the cluster configuration. Set
    `spock.use_native_failover_slots` to `on`, or remove it, under
    `postgresql.parameters` in `n1`'s local Patroni configuration and
    reload it with
    `patronictl -c /path/to/n1_patroni.yml reload n1-cluster n1 --force`,
    because a restart alone doesn't reread the YAML, or clear an
    `ALTER SYSTEM` value with
    `ALTER SYSTEM RESET spock.use_native_failover_slots;`, then restart
    `n1` and check again.

    Then bring up `n1_standby` as a new member: its old data directory
    holds the old, now-incompatible major version and cannot be
    reused. Run Patroni on the standby's own host, pointed at the same
    `scope` and DCS, under the member name `n1_standby`, with an empty
    `data_dir`. Patroni finds the cluster in the DCS and, on first
    start, runs `pg_basebackup` itself against `n1` to populate that
    empty directory. If `n1_standby` was already under Patroni, edit
    its existing config to the values below:

    ```yaml
    scope: n1-cluster
    namespace: /service/
    name: n1_standby

    restapi:
      listen: 127.0.0.1:8542
      connect_address: 127.0.0.1:8542

    etcd3:
      hosts: 127.0.0.1:2379

    postgresql:
      listen: 127.0.0.1:5442
      connect_address: 127.0.0.1:5442
      data_dir: /path/to/data/n1_standby_new
      bin_dir: /usr/pgsql-18/bin   # /usr/lib/postgresql/18/bin on Ubuntu or Debian
      pgpass: /path/to/n1_standby.pgpass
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
            max_connections: 100   # use the source node's value
    ```

    ```bash
    patroni /path/to/n1_standby_patroni.yml
    ```

14. Confirm `n1_standby` joined and is streaming before moving on:

    ```bash
    patronictl -c /path/to/n1_patroni.yml list n1-cluster
    ```

15. After step 20 recreates the subscriptions, confirm on `n1_standby`
    (`psql -p 5442 -d inventory`) that Spock's slots have synced. Every `spk_`
    slot that `n1` lists must appear on `n1_standby` with `synced = t`,
    `failover = t`, and an empty `invalidation_reason`; a name missing from
    the standby is a slot that won't survive a failover. A primary's slots
    never show `synced = t`, and `n1` has no Spock slots until step 20:

    ```sql
    SELECT slot_name, synced, failover, invalidation_reason
    FROM pg_replication_slots
    WHERE slot_type = 'logical'
      AND NOT temporary;
    ```

    Newly synced slots can take a minute or more to appear on the standby
    while the node is still drained, because a slot syncs only once the
    remote slot advances. If a name is missing, wait and rerun the query. If
    it is still missing, check again after step 22 restores traffic before
    you treat the slot as missing.

16. `synchronized_standby_slots` names a Patroni-managed physical
    slot, and Patroni auto-creates one such slot per standby member -
    on whichever node is currently primary - named after that standby
    member rather than after its role. Today that slot is named
    `n1_standby` and exists on `n1`; if `n1_standby` is ever promoted,
    that slot disappears and a new one named `n1` appears on
    `n1_standby` instead, representing `n1` as the new standby. The
    `on_role_change` callback named in both Patroni configurations
    above resets the setting on a future promotion to whichever member
    is then the standby. Patroni reads its local configuration only at
    start and on reload, so if you add the callback to a member that is
    already running, reload it afterwards:

    ```bash
    patronictl -c /path/to/n1_patroni.yml reload n1-cluster --force
    ```

    The following script, deployed on `n1` with `SIBLING_MEMBER` set
    to `n1_standby` and `LOCAL_PORT` set to `5432` (and on
    `n1_standby` with them set to `n1` and `5442`), sets
    `synchronized_standby_slots` to the other member's name whenever
    this node becomes the primary. Set `SUPERUSER` to the superuser that
    `authentication.superuser` names in step 12. The script connects to
    the `postgres` database, because without `-d` `psql` connects to a
    database named after the user, which might not exist:

    ```bash
    #!/bin/bash
    # Patroni on_role_change callback.
    # Patroni invokes this script as:
    #   <script> <action> <role> <scope>
    # so the role is $2, not $1.
    # Resets synchronized_standby_slots to the sibling member's name
    # whenever Patroni promotes this node to primary.
    ROLE="$2"
    SIBLING_MEMBER="n1_standby"
    LOCAL_PORT="5432"
    SUPERUSER="postgres"

    if [ "$ROLE" = "master" ] || [ "$ROLE" = "primary" ]; then
      psql -p "${LOCAL_PORT}" -U "${SUPERUSER}" -d postgres -c \
        "ALTER SYSTEM SET synchronized_standby_slots = '${SIBLING_MEMBER}';"
      psql -p "${LOCAL_PORT}" -U "${SUPERUSER}" -d postgres -c "SELECT pg_reload_conf();"
    fi
    ```

17. The callback only fires on a future promotion, so set the initial
    value by hand now, on `n1` while it is still the leader. Connect as
    the superuser that `authentication.superuser` names, in place of
    `postgres` if step 12 named another:

    ```bash
    psql -p 5432 -U postgres -d postgres -c \
      "ALTER SYSTEM SET synchronized_standby_slots = 'n1_standby';"
    psql -p 5432 -U postgres -d postgres -c "SELECT pg_reload_conf();"
    ```

18. Plan for a later promotion of `n1_standby`, but don't run the commands
    in this step now. Before step 20, `node_add_interface` fails with
    `node n1 not found`, because dropping the last subscription to `n1`
    removed its node record on the other nodes; after step 20, an extra
    interface makes `spock.show_all_subscription_status()` report its
    subscriptions as `down`. Run them only when you promote. A later
    promotion is a separate event from this setup, and needs its own plan: Spock's subscriptions on `n2` and
    `n3` connect to `n1` using whichever address was configured when
    those subscriptions were created, and Patroni does not repoint
    that address for them. If `n1` is reachable only through a VIP or
    DNS record that Patroni (or `keepalived` alongside it) moves to
    whichever member is primary, no further Spock-level action is
    needed after a promotion. Without such an abstraction in front of
    the pair, repoint each subscription by hand after a promotion,
    from any node whose subscription still points at the old address.

    After a promotion, the former primary keeps its own copies of Spock's
    slots, which aren't synchronized, and slot synchronization on it stops
    with `same name slot ... already exists on the standby`. Until you drop
    those copies on the former primary, or the roles switch back, it gives
    no slot-failover protection. Drop them only after every subscription has
    been repointed, as described in step 3 of
    [Updating the Postgres Version with a Rolling Update](zodan/zodan_rolling_pg_version_tutorial.md#rolling-the-update-across-the-cluster).

    `node_add_interface` writes only to the local node catalog; it is
    not replicated. Run it on every node whose subscription you will
    repoint, here `n2` and `n3`, since `sub_alter_interface` looks the
    interface up locally:

    ```sql
    SELECT spock.node_add_interface('n1', 'n1_standby_interface',
      'host=127.0.0.1 dbname=inventory port=5442 user=pgedge password=<pgedge-password>');
    ```

    Then run `sub_alter_interface` on each of those nodes. The
    subscriptions it names are the ones step 20 recreates, so this only
    applies once step 20 is done:

    ```sql
    SELECT spock.sub_alter_interface('sub_n1_n2', 'n1_standby_interface');
    ```

    `spock.gen_sub_name(provider_node, subscriber_node)` names each
    subscription, so `sub_n1_n2` is the subscription on `n2` whose
    provider is `n1`; confirm the exact names for your cluster with
    `SELECT sub_name FROM spock.subscription;` on each node before
    repointing them.

19. Put `n1`'s replication origins back where step 3 recorded them,
    before its subscriptions run again. For each subscription, create
    the origin if `pg_upgrade` did not keep it, then advance it to the
    recorded LSN:

    ```sql
    -- On n1, once per row recorded in step 3
    SELECT pg_replication_origin_create('<sub_slot_name>')
    WHERE NOT EXISTS (SELECT 1 FROM pg_replication_origin
                      WHERE roname = '<sub_slot_name>');
    SELECT pg_replication_origin_advance('<sub_slot_name>', '<remote_lsn>'::pg_lsn);
    ```

    Confirm each origin now shows its recorded LSN:

    ```sql
    SELECT external_id, remote_lsn FROM pg_replication_origin_status;
    ```

20. On every other node, recreate its subscription to `n1` from the
    definition recorded in step 2. Do not copy data: step 2 made sure
    every node already held all of `n1`'s changes, and `n1` has taken
    no writes since. The following example recreates the subscription
    on `n2` whose provider is `n1`:

    ```sql
    -- On n2, then the matching subscription on n3
    SELECT spock.sub_create(
      subscription_name     := 'sub_n1_n2',
      provider_dsn          := 'host=127.0.0.1 dbname=inventory port=5432 user=pgedge password=<pgedge-password>',
      replication_sets      := '<recorded sub_replication_sets>',
      forward_origins       := '<recorded sub_forward_origins>',
      apply_delay           := '<recorded sub_apply_delay>',
      force_text_transfer   := <recorded sub_force_text_transfer>,
      skip_schema           := '<recorded sub_skip_schema>',
      synchronize_structure := false,
      synchronize_data      := false
    );
    ```

    Write the recorded `t` and `f` values as `true` and `false`, and never
    pass NULL: `sub_create` is a strict function, so a NULL argument makes it
    return NULL and create nothing, without an error.

    Do not set `synchronize_data := true` here. The data sync copies
    each table into the existing one without emptying it first, so it
    fails on the rows the node already holds.

21. Re-enable `n1`'s own subscriptions, then confirm every
    subscription to and from `n1` reports `replicating`:

    ```sql
    -- On n1, once per subscription
    SELECT spock.sub_enable('sub_n2_n1', true);
    SELECT spock.sub_enable('sub_n3_n1', true);
    ```

    Then check the status of every subscription in the cluster:

    ```sql
    CALL spock.show_all_subscription_status(
      'host=127.0.0.1 dbname=inventory port=5432 user=pgedge password=<pgedge-password>',
      true
    );
    ```

    A subscription can report `initializing` for a short time after it
    is enabled. Rerun the check until every subscription reports
    `replicating` before you continue.

22. Restore traffic to the node at the load balancer, pooler, or
    application layer.

With `n1` upgraded, repeat steps 1 through 22 for `n2` and `n3`.

Each node's standby must be built from a `pg_basebackup` against that
specific node, never against another one - `n2_standby` streams from
`n2`, not from `n1`, even though Spock keeps their table data
identical.

!!! hint

    A physical standby is tied to the exact system identifier and
    Spock catalog rows (its own `spock.node`/`spock.subscription`
    entries) of the instance it shadows, so it can be promoted into
    that instance's exact identity; a standby built from `n1` and
    promoted in place of `n2` would still carry `n1`'s identity and
    subscriptions, breaking the mesh rather than replacing `n2`.

Each node's physical standby, if it has one, also belongs under its
own Patroni scope (`n2-cluster`, `n3-cluster`) with its own leader -
never add `n2` or `n3` as a member of `n1-cluster`. Patroni elects one
primary per scope, and `n1`, `n2`, and `n3` each remain independent
primaries in the Spock mesh, not standbys of one another. The DCS
deployment itself can still be shared: one etcd cluster can serve
every node's Patroni scope, so long as each scope's name is unique.

## Re-enabling DDL Replication

Once every node is upgraded, turn automatic DDL replication back on,
on every node, as in [Upgrading Spock](../upgrading_spock.md):

```sql
ALTER SYSTEM SET spock.enable_ddl_replication = on;
SELECT pg_reload_conf();
```

`ALTER SYSTEM` isn't copied to physical standbys, so a promoted standby would
still have DDL replication off. For each Patroni pair, set the value in the
cluster configuration as well, so that both members keep it; repeat for
`n2-cluster` and `n3-cluster`:

```bash
patronictl -c /path/to/n1_patroni.yml edit-config n1-cluster --force \
  -p spock.enable_ddl_replication=on
```

On a standby that isn't under Patroni, run the same `ALTER SYSTEM` command
and reload. Confirm the value on each primary and standby with
`SHOW spock.enable_ddl_replication;`.

If a Patroni standby still shows `off`, its base backup copied an
`ALTER SYSTEM` value from the primary's `postgresql.auto.conf`, which
overrides the cluster configuration. Reset it on that standby, then check
again:

```sql
ALTER SYSTEM RESET spock.enable_ddl_replication;
SELECT pg_reload_conf();
```

## Verifying the Rollout

When every node has been upgraded, confirm the whole cluster runs the
target PostgreSQL version and reports a clean replication topology:

```sql
SELECT * FROM dblink(
  'host=127.0.0.1 dbname=inventory port=5432 user=pgedge password=<pgedge-password>',
  'SHOW server_version'
) AS t(pg_version text);

CALL spock.show_all_subscription_status(
  'host=127.0.0.1 dbname=inventory port=5432 user=pgedge password=<pgedge-password>',
  true
);
```

Run the `dblink` query once per node, changing the port.

The following table describes what to check in the output before
considering the rollout complete:

| Field | What to confirm |
|---|---|
| PostgreSQL version | Every node reports the target version. |
| Subscription status | Every subscription between every pair of nodes reports `replicating`. |

## Troubleshooting

- **`pg_upgrade --check` reports an incompatible extension version.**
  Install the Spock build for the target PostgreSQL version on the
  node before upgrading; `pg_upgrade` checks that every extension in
  the old cluster has a matching library available for the new one.

- **`pg_upgrade --link` fails with `could not create hard link between
  old and new data directories`.** The old and new data directories
  are on different filesystems or volumes. Place the new data
  directory on the same filesystem as the old one, or run without
  `--link` and accept the storage cost of a full copy.

- **A subscription on the upgraded node fails because its replication
  origin does not exist.** The origin was not restored before the
  subscription was enabled. Disable it, restore the origin as in step
  19 from the position recorded in step 3, then enable it again.

- **The application still routes traffic to a node that is down for
  upgrade.** Confirm the load balancer, pooler, or application-level
  routing actually removed the node from rotation in step 1 before you
  stopped it in step 3, rather than relying on connection failures to
  redirect traffic.

For more information, review the following resources:

- [Modifying a Cluster](index.md)
- [Logical Slot Failover (HA Standby)](../logical_slot_failover.md)
- [Tutorial: Updating the Postgres Version with a Rolling
  Update](zodan/zodan_rolling_pg_version_tutorial.md)
