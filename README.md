# Spock Multi-Master Replication for PostgreSQL

[![Regression Tests and Spockbench](https://github.com/pgEdge/spock/actions/workflows/spockbench.yml/badge.svg)](https://github.com/pgEdge/spock/actions/workflows/spockbench.yml)

## Table of Contents

- [Introduction](docs/index.md)
- [Installing and Configuring Spock](docs/install_spock.md)
- [Getting Started](docs/getting_started.md)
- [Using Advanced Configuration Options](docs/configuring.md)
- [Upgrading a Spock Installation](docs/upgrading_spock.md)
- [Spock's Conflict Avoidance Options](docs/conflicts.md)
- Spock's Management Features
  - [Managing a Spock Installation](docs/managing/index.md)
  - [Replicating Partitioned Tables](docs/managing/partition_mgmt.md)
  - [Using Batch Inserts](docs/managing/batch_inserts.md)
  - [Filtering Data](docs/managing/filtering.md)
  - [Using Spock in Read-Only Mode](docs/managing/read_only.md)
  - [Using a Trigger to Manage Replication Set Membership](docs/managing/repset_trigger.md)
  - [Using Snowflake Sequences](docs/managing/snowflake.md)
  - [Using Lolor to Manage Large Objects](docs/managing/lolor.md)
  - [Using Automatic DDL Replication](docs/managing/spock_autoddl.md)
- Adding or Removing Nodes
  - [Modifying a Cluster](docs/modify/index.md)
  - Using Zodan
    - [Modifying your Cluster with Zodan](docs/modify/zodan/index.md)
    - [Using Zodan Scripts and Workflows](docs/modify/zodan/zodan_readme.md)
    - [Adding a Node with Zero Downtime](docs/modify/zodan/zodan_tutorial.md)
  - [Adding a Node with Minimal Downtime with pgBackRest](docs/modify/add_node_pgbackrest.md)
- Monitoring a Cluster
  - [Monitoring the Configuration and Health of a Cluster](docs/monitoring/index.md)
  - [Finding Cluster Information](docs/monitoring/spock_info.md)
  - [Monitoring a Node with the Status Views](docs/monitoring/node_monitoring.md)
  - [Using Lag Tracking to Evaluate your Cluster](docs/monitoring/lag_tracking.md)
  - [Using a Sync Event to Monitor Node Content](docs/monitoring/spock_sync_event.md)
- Using Spock Functions
  - [Function List](docs/spock_functions/index.md)
  - [Node Management Functions](docs/spock_functions/node_mgmt.md)
  - [Replication Set Management Functions](docs/spock_functions/repset_mgmt.md)
  - [Subscription Management Functions](docs/spock_functions/sub_mgmt.md)
  - [Cluster Management Functions](docs/spock_functions/gen_mgmt.md)
- [Limitations](docs/limitations.md)
- [Troubleshooting](docs/troubleshooting.md)
- [FAQ](docs/FAQ.md)
- [Release Notes](docs/spock_release_notes.md)

## Spock Multi-Master Replication for PostgreSQL - Prerequisites and Requirements

The Spock extension provides multi-master replication for PostgreSQL versions 15, 16, 17, and 18, with preliminary support for PostgreSQL 19 (not for production use until PostgreSQL 19 is released). Take the following requirements into consideration as you design your cluster:

* You will need to install the `Spock` extension on each node in your cluster.  If you're performing a major version upgrade, the old node can be running a recent version of pgLogical2 before upgrading it to become a Spock node.

* On each node in your cluster, tables must have the same name and reside in the same schema. To check the table name and schema name of an existing table, you can connect to the database with [psql](https://www.postgresql.org/docs/17/app-psql.html) and use the `\d` meta-command:

`SELECT schemaname, tablename FROM pg_tables ORDER BY schemaname, tablename;`

For example:

```sql
lcdb=# \d
               List of relations
 Schema |      Name      |   Type   |  Owner
--------+----------------+----------+----------
 public | table_a        | table    | ec2-user
 public | table_a_id_seq | sequence | ec2-user
 public | table_b        | table    | ec2-user
 public | table_b_id_seq | sequence | ec2-user
 public | table_c        | table    | ec2-user
 public | table_c_id_seq | sequence | ec2-user
(6 rows)

```

* Each table must also have the same columns and primary keys, with the same data types in each column.  To review detailed information for all tables within a specific schema, connect to the database with psql and use the `\d schema_name.*` command; for example:

```sql
lcdb=# \d public.*
                                   Table "public.table_a"
   Column   |           Type           | Collation | Nullable |           Default
------------+--------------------------+-----------+----------+------------------------------
 id         | bigint                   |           | not null | generated always as identity
 name       | text                     |           | not null |
 qty        | integer                  |           | not null |
 created_at | timestamp with time zone |           | not null | now()
Indexes:
    "table_a_pkey" PRIMARY KEY, btree (id)

                       Sequence "public.table_a_id_seq"
  Type  | Start | Minimum |       Maximum       | Increment | Cycles? | Cache
--------+-------+---------+---------------------+-----------+---------+-------
 bigint |     1 |       1 | 9223372036854775807 |         1 | no      |     1
Sequence for identity column: public.table_a.id

     Index "public.table_a_pkey"
 Column |  Type  | Key? | Definition
--------+--------+------+------------
 id     | bigint | yes  | id
primary key, btree, for table "public.table_a"
...
```

* `CHECK` constraints and `NOT NULL` constraints must be the same or more permissive on any standby node that acts only as a subscriber.

For more information about the Spock extension's advanced functionality, visit the [Spock documentation](docs/index.md).


## Building the Spock Extension

You will need to build the Spock extension on a patched PostgreSQL source tree to which you have applied version-specific `.diff` files from the `spock/patches/Postgres-version` directory. The high-level steps to build Postgres and the spock extension are:

1. Install `git`, `patch`, Perl, and the Postgres build tools (`bison`, `flex`, and `pkg-config`), and get the [Postgres source](https://www.postgresql.org/docs/current/install-getsource.html).

2. In the Postgres source directory, clone the `pgedge/spock` repository:

   `git clone https://github.com/pgEdge/spock.git`

3. Apply every patch for your Postgres major version from the version-specific subdirectory of the [spock repo](https://github.com/pgEdge/spock/tree/main/patches), in the numerical order designated by their prefixes (for example, `pg16-015-attoptions.diff`, then `pg16-025-logical_commit_clock.diff`, then `pg16-030-per-subtrans-commit-ts.diff`). For PostgreSQL 18, for example:

   `for p in spock/patches/18/*.diff; do patch -p1 < "$p"; done`

4. `configure`, `make`, and `make install` the Postgres server as described in the [PostgreSQL documentation](https://www.postgresql.org/docs/current/install-make.html).

5. When the build completes, add the directory that contains your `pg_config` file to your `PATH` variable:

   `export PATH=/path/to/pg/bin:$PATH`

6. Next, move into the `spock` directory, run `make`, and then install Spock. Pass the same `PG_CONFIG` to both commands; an exported `PG_CONFIG` otherwise overrides the one on your `PATH` for `make`. If Postgres is installed in a directory you can't write to, use `sudo` for the install, which resets `PATH`:

   `cd spock && make PG_CONFIG=$(command -v pg_config) && sudo make install PG_CONFIG=$(command -v pg_config)`

7. Then, update your Postgres `postgresql.conf` file with the following
   settings. Spock requires `track_commit_timestamp = on`; the server doesn't
   start with Spock loaded when it is off:

   ```ini
   wal_level = logical
   shared_preload_libraries = 'spock'
   track_commit_timestamp = on
   output_plugin_libraries = 'pgoutput, test_decoding, spock_output'
   ```

   Set `output_plugin_libraries` only if your server has that parameter: it was
   added by a 2026 security fix (CVE-2026-6471), and unless `spock_output` is
   listed there logical decoding fails with `library "spock_output" may not be
   used as an output plugin` — on established clusters as well as new ones,
   because the check runs every time decoding starts. On a release predating
   the fix the parameter does not exist and setting it stops the server from
   starting; check with
   `SELECT current_setting('output_plugin_libraries', true)`.

8. Then, connect to the server and use the `CREATE EXTENSION` command to create the spock extension on each node in the database you wish to replicate:

   `CREATE EXTENSION spock;`

## Building the Spock Documentation

The Spock documentation uses [MkDocs](https://www.mkdocs.org) with the [Material theme](https://squidfunk.github.io/mkdocs-material/) to generate styled static HTML documentation from Markdown files in the `docs` directory.

To build the documentation, and run a development server for live previewing:

1) Create a Python virtual environment:
    ```bash
    python3 -m venv spock-docs-venv
    ```

2) Activate the virtual environment:
    ```bash
    source spock-docs-venv/bin/activate
    ```

3) Install MkDocs:
    ```bash
    pip install mkdocs mkdocs-material
    ```

4) Run the local MkDocs server for testing:
    ```bash
    mkdocs serve
    INFO    -  Building documentation...
    INFO    -  Multirepo plugin importing docs...
    INFO    -  Cleaning site directory
    INFO    -  Multirepo plugin is cleaning up temp_dir/
    INFO    -  Documentation built in 0.18 seconds
    INFO    -  [14:32:14] Watching paths for changes: 'docs', 'mkdocs.yml'
    INFO    -  [14:32:14] Serving on http://127.0.0.1:8000/
    ```

### Basic Configuration and Usage

Before configuring a replication cluster, you will need to perform the following steps on each node of the cluster:

* build Postgres and Spock, and create the Spock extension.
* initialize identical databases.
* modify the `postgresql.conf` file to support logical decoding and automatic
  DDL replication.
* modify the `pg_hba.conf` file and any firewalls to ensure you have connectivity between nodes.

**Configuration Settings**

Modify the `postgresql.conf` file, adding the following settings. Spock
requires `track_commit_timestamp = on`; the server doesn't start with Spock
loaded when it is off:

    wal_level = 'logical'
    max_worker_processes = 20   # see docs/sizing.md
    max_replication_slots = 10  # two per subscriber, per replicated database,
                                # plus one per physical standby
                                # plus two for backups and tooling
    max_wal_senders = 10        # keep equal to max_replication_slots
    shared_preload_libraries = 'spock'
    track_commit_timestamp = on
    output_plugin_libraries = 'pgoutput, test_decoding, spock_output'
                                # required on newer Postgres versions; must be additive

PostgreSQL 15.19, 16.15, 17.11, 18.6, and 19 (and their later minor releases) require every logical decoding output plugin to be named in the `output_plugin_libraries` parameter before it can be used. Spock decodes with the `spock_output` plugin, so `spock_output` must appear in this list on every node, physical standbys included, or logical decoding fails with `library "spock_output" may not be used as an output plugin`. Add the parameter only on a server that has it (see step 7 of the build instructions above): on an older release an unrecognised parameter stops the server from starting. See [Configuring Spock](docs/configuring.md).

You'll also want to enable automatic ddl replication on each node; add these GUCs to the `postgresql.conf` file as well:

    spock.enable_ddl_replication=on
    spock.include_ddl_repset=on

You also need to configure your `pg_hba.conf` file to allow connections between your nodes and ensure that firewalls do not block access. Logical replication connections are treated by `pg_hba.conf` as regular connections to the provider database.

After modifying the configuration files, restart the Postgres server; for example:

`pg_ctl -D /path/to/data_directory restart`

**Configuring Replication**

First, we'll invoke the `spock.node_create` command on each node in the cluster.  For example, the following command creates a node named `n1` that can be accessed via the connection string specified with the `dsn` variable:

    SELECT spock.node_create(
        node_name := 'n1',
        dsn := 'host=10.0.0.5 port=5432 dbname=acctg'
    );

Use the following command to create a node named n2:

    SELECT spock.node_create(
        node_name := 'n2',
        dsn := 'host=10.0.0.7 port=5432 dbname=acctg'
    );

Next, create the subscriptions between the nodes. Since this is multi-master replication, each node acts as both a subscriber and provider. The first command creates a subscription between `n1` and `n2`:

    SELECT spock.sub_create(
        subscription_name := 'sub_n1n2',
        provider_dsn := 'host=10.0.0.7 port=5432 dbname=acctg'
    );

The command invoked on `n1` specifies the subscription name (`sub_n1n2`) and the connection string for the node it is subscribing to (`n2`).  Next, create a subscription on `n2` that connects to `n1`:


    SELECT spock.sub_create(
        subscription_name := 'sub_n2n1',
        provider_dsn := 'host=10.0.0.5 port=5432 dbname=acctg'
    );

To start replication, we'll add tables with [pgbench](https://www.postgresql.org/docs/current/pgbench.html); since we enabled automatic ddl replication, we'll add the tables on `n1`, and they'll automatically propagate to `n2`:

    /path to pgbench/pgbench -i -s 10 acctg

Then, to confirm replication, you can connect to both `n1` and `n2` with psql and check for pgbench tables.

    psql (17.x)
    Type "help" for help.

    bench=# \dt
                   List of relations
     Schema |       Name        | Type  |  Owner
    --------+-------------------+-------+---------
     public | pgbench_accounts  | table | postgres
     public | pgbench_branches  | table | postgres
     public | pgbench_history   | table | postgres
     public | pgbench_tellers   | table | postgres
    (4 rows)


**Deploying Spock Clusters in Containers and with Ansible**

The pgEdge Github sites hosts repositories that contain artifacts that you can use to simplify spock cluster deployment; for more information, visit:

* [Deploying spock with Ansible](https://github.com/pgEdge/pgedge-ansible)
* [Deploying spock in a Container](https://docs.pgedge.com/container)


### Upgrading

You cannot roll back an upgrade because of changes to the catalog tables; before starting an upgrade, make sure you have a current backup of your cluster so you can recreate the original cluster if needed.

Then, to upgrade the version of spock that you use to manage your replication cluster, you can remove, build, and upgrade the spock extension like you would any other [PostgreSQL extension](https://www.postgresql.org/docs/17/extend-extensions.html#EXTEND-EXTENSIONS-UPDATES).

You don't need to run `ALTER EXTENSION spock UPDATE` yourself. When the server restarts with the new Spock library, Spock runs it automatically in each database where the extension is installed. For details, see [Upgrading a Spock Installation](docs/upgrading_spock.md).

To review the spock license, see the [PostgreSQL License](LICENSE.md).
