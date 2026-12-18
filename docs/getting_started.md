# Creating a Spock Cluster: End-to-End Installation Guide

This guide walks you through installing Spock and creating a two-node
active-active replication cluster.

Before you begin, ensure you have met the following prerequisites:

- Each node must be a physical or virtual machine with network connectivity.
- You must have administrative access to both nodes.
- A basic familiarity with PostgreSQL and command-line operations is required.

The installation process follows these steps:

1. [Configuring the pgEdge Repository](#configuring-the-pgedge-repository).
2. [Installing Postgres and Spock](#installing-postgres-and-spock), or
   [Installing from Source](#installing-from-source-alternative-path).
3. [Configuring PostgreSQL for Spock Replication](#configuring-postgresql-for-spock-replication).
4. [Creating the Spock Extension](#creating-the-spock-extension).
5. [Creating Nodes and Configuring Replication](#creating-nodes-and-configuring-replication),
   including automatic DDL replication.
6. [Verifying the Cluster](#verifying-the-cluster).
7. [Testing Replication](#testing-replication).

## <a name="install-pgedge-enterprise-postgres-recommended-path"></a>Installing pgEdge Enterprise Postgres (Recommended Path)

This section describes how to install pgEdge Enterprise Postgres with
Spock on each node from the pgEdge repository.

### Configuring the pgEdge Repository

Spock's packages come from the pgEdge package repository. Access to the
repository requires a
[client certificate](https://docs.pgedge.com/enterprise/#obtaining-and-installing-a-repository-certificate)
from pgEdge; each node must register for its own certificate. Configure the
repository and install the certificate on each node by following the steps
in the pgEdge Enterprise Postgres documentation:

- For RHEL, Oracle Linux, AlmaLinux, and Rocky Linux, see
  [Configuring the Repository on Enterprise Linux](https://docs.pgedge.com/enterprise/el/configure-repo/).
- For Debian and Ubuntu, see
  [Configuring the Repository on Debian and Ubuntu](https://docs.pgedge.com/enterprise/debian/configure-repo/).

The documentation details the platform requirements, disabling the PGDG
repository, installing the repository package, and requesting and installing
the certificate.

### Installing Postgres and Spock

After the repository is enabled, install your preferred PostgreSQL version.
The examples use PostgreSQL 18. If you switch to 15, 16, 17, or 19, update
every versioned package, path, and service name in the snippets below.

For RHEL/Rocky Linux/AlmaLinux:

```bash
sudo dnf install -y pgedge-postgresql18-server pgedge-postgresql18-contrib pgedge-spock60_18
```

For Ubuntu/Debian:

```bash
sudo apt-get install -y pgedge-postgresql-18 pgedge-postgresql-18-spock60
```

On Enterprise Linux, initialize the PostgreSQL database cluster and start
the service on each node:

```bash
sudo /usr/pgsql-18/bin/postgresql-18-setup initdb
sudo systemctl enable postgresql-18
sudo systemctl start postgresql-18
```

On Ubuntu or Debian, the package creates and starts the cluster
automatically. To confirm that the cluster is running, use the following
command:

```bash
sudo pg_lsclusters
```

In the following example, the `psql` command connects to PostgreSQL to
verify the installation:

```bash
sudo -u postgres psql -U postgres -p 5432
```

After you connect, confirm that you can see the configuration file locations.

In the following example, the `SHOW` commands display the PostgreSQL
configuration file locations:

```sql
postgres=# SHOW data_directory;
     data_directory
------------------------
 /var/lib/pgsql/18/data
(1 row)

postgres=# SHOW config_file;
              config_file
----------------------------------------
 /var/lib/pgsql/18/data/postgresql.conf
(1 row)

postgres=# SHOW hba_file;
              hba_file
------------------------------------
 /var/lib/pgsql/18/data/pg_hba.conf
(1 row)
```

On Ubuntu and Debian, the data directory is `/var/lib/postgresql/18/main`, and
`postgresql.conf` and `pg_hba.conf` are in `/etc/postgresql/18/main/`.

These packages install PostgreSQL and Spock. Other pgEdge components, such as
ACE, Snowflake sequences, LOLOR, and pgBackRest, are separate packages: install
them individually, or install the `pgedge-enterprise-all_18` package
(`pgedge-enterprise-all-18` on Ubuntu and Debian) to get every component.

## Installing from Source (Alternative Path)

If you prefer to build Spock from source instead of using pgEdge Enterprise
Postgres, follow these steps.

1. Install `git`, `patch`, Perl, and the PostgreSQL build tools (`bison`,
    `flex`, and `pkg-config`); the PostgreSQL build uses Perl to regenerate
    files that the Spock patches change. On Enterprise Linux, use the
    following command:

    ```bash
    sudo dnf install -y bison flex patch git perl pkg-config
    ```

    On Ubuntu and Debian, use the following command:

    ```bash
    sudo apt-get install -y pkg-config bison flex patch git perl
    ```

2. Download PostgreSQL source code from the [Postgres project](https://www.postgresql.org/ftp/source/)
    and navigate to the source directory.

3. Clone the Spock repository with the following command:

    ```bash
    git clone https://github.com/pgEdge/spock.git
    ```

4. Apply every patch for your PostgreSQL major version from
    `spock/patches/<version>`, in order. In the following example, the command
    applies the PostgreSQL 18 patches:

    ```bash
    for p in spock/patches/18/*.diff; do patch -p1 < "$p"; done
    ```

5. Configure, build, and install PostgreSQL as described in the
    [Postgres documentation](https://www.postgresql.org/docs/current/installation.html).

6. Add the directory that contains the `pg_config` file to your PATH with
    this command:

    ```bash
    export PATH=/path/to/pg/bin:$PATH
    ```

7. Build and install Spock with the following commands:

    ```bash
    cd spock
    make PG_CONFIG=$(command -v pg_config)
    sudo make install PG_CONFIG=$(command -v pg_config)
    ```

    Pass the same `PG_CONFIG` to both commands; an exported `PG_CONFIG`
    otherwise overrides the one on your `PATH` for `make`. If PostgreSQL is
    installed in a directory you can write to, you can run `make install`
    without `sudo`. With `sudo`, pass `PG_CONFIG`, because `sudo` resets
    `PATH`.

Repeat the installation process on both nodes.

After building from source, use [initdb](https://www.postgresql.org/docs/18/app-initdb.html)
to initialize a PostgreSQL cluster on each node. The operating system user
that runs `initdb` becomes the cluster's superuser. The examples in this
guide connect as `postgres`, so run `initdb` as the `postgres` user, or use
your user's name in place of `postgres` in the `psql -U` commands.

## Configuring PostgreSQL for Spock Replication

On each node, edit the `postgresql.conf` file and add the required
parameters to the end of the file.

In the following example, the parameters enable logical replication, load
the Spock extension, and turn on commit timestamps, which Spock requires to
resolve conflicts:

```ini
wal_level = logical
max_worker_processes = 20   # see the sizing guide
max_replication_slots = 10  # two per subscriber, per replicated database,
                            # plus one per physical standby; 10 covers a
                            # four-node mesh replicating one database
max_wal_senders = 10        # keep equal to max_replication_slots
shared_preload_libraries = 'spock'
track_commit_timestamp = on
listen_addresses = '*'
output_plugin_libraries = 'pgoutput, test_decoding, spock_output'
                            # only on servers that have this parameter; see below
```

!!! info "Sizing `max_worker_processes`"

    This parameter covers more than one worker per node: Spock runs a
    supervisor, a slot sync worker (on PostgreSQL 15 through 17, present on
    every node, primary or standby), a manager for *every* connectable
    database in the instance (including `postgres` and `template1`), an apply
    worker per subscription, and a sync worker per subscription during table
    synchronization.
    Subscriptions are created per database, so their count is the number of
    other nodes *multiplied by* the number of replicated databases. The pool
    is also shared with parallel query workers. See
    [Sizing Postgres Resources for Spock](sizing.md) for the formulas.

!!! note

    Set `output_plugin_libraries` only if your server supports that parameter
    (PostgreSQL 15.19, 16.15, 17.11, 18.6, 19.0, and later minor releases); see
    [Configuring Spock](configuring.md). If the parameter already lists other
    plugins, keep them and add `spock_output` to the list.

!!! note

    - PostgreSQL 15-17: The `max_replication_slots` parameter controls
      both slots and replication origin states. Account for both when
      sizing (one origin per subscription, and subscriptions are counted
      per replicated database).

    - PostgreSQL 18+: A new parameter `max_active_replication_origins`
      separately controls origin states. The default value is 10, which
      may be insufficient. Set the value to at least the number of
      subscriptions this node applies - `(nodes - 1) x replicated
      databases` in a full mesh - plus headroom.

After modifying `postgresql.conf`, restart PostgreSQL using your
OS-specific command. For a source build, run
`pg_ctl -D /path/to/data restart` as the user that owns the data directory,
giving the full path with `sudo` (for example,
`sudo -u postgres /path/to/pg/bin/pg_ctl -D /path/to/data restart`), because
`sudo` resets `PATH`.
For a package installation, use the following `systemctl` commands to
restart and verify the PostgreSQL service.

On Enterprise Linux:

```bash
sudo systemctl restart postgresql-18
sudo systemctl status postgresql-18
```

On Ubuntu or Debian, the service for the `18/main` cluster is
`postgresql@18-main`:

```bash
sudo systemctl restart postgresql@18-main
sudo systemctl status postgresql@18-main
```

Verify the service is active and running.

Then, on each node, modify the [`pg_hba.conf`](https://www.postgresql.org/docs/18/auth-pg-hba-conf.html)
file to allow connections between the nodes.

Add entries for both regular and replication connections. Replace
`<node_1_IP_address>` and `<node_2_IP_address>` with your actual IP
addresses.

In the following example, the configuration entries allow connections
from both nodes:

```conf
# Regular connections
host    all          all          <node_1_IP_address>/32    trust
host    all          all          <node_2_IP_address>/32    trust
host    all          all          <subnet_address>/24     trust

# Replication connections
host    replication  all          <node_1_IP_address>/32    trust
host    replication  all          <node_2_IP_address>/32    trust
```

!!! warning

    The example above uses `trust` authentication for simplicity and is
    not recommended for production systems. In production, use
    appropriate authentication methods like `scram-sha-256` or `md5`.

After modifying `pg_hba.conf`, reload the server configuration to apply the
changes (no restart required):

```sql
SELECT pg_reload_conf();
```

## Creating the Spock Extension

On each node, connect to PostgreSQL and create the Spock extension.

In the following example, the `psql` command connects to PostgreSQL:

```bash
sudo -u postgres psql -U postgres -p 5432
```

For a source build, run `psql -U postgres -p 5432` without `sudo`, because
`sudo` resets `PATH` and can't find the source build's `psql`.

In the following example, the `CREATE EXTENSION` command creates the
Spock extension:

```sql
postgres=# CREATE EXTENSION spock;
CREATE EXTENSION
```

!!! warning

    Spock uses the `spock` schema to provide replication functionality.
    Do not create, modify, or delete objects in the `spock` schema
    directly. Use Spock functions and procedures to manage replication.

## Creating Nodes and Configuring Replication

This section describes how to set up bidirectional replication between the two nodes.
For this guide, the nodes are named `n1` and `n2`.

### On Node 1 (n1)

Follow these steps to create the node definition and add tables to the
replication set.

1. Create the node definition with the following command:

    ```sql
    SELECT spock.node_create(
        node_name := 'n1',
        dsn := 'host=<n1_ip_address> port=<n1_port> dbname=<db_name>'
    );
    ```

2. Add tables to the default replication set with this command:

    ```sql
    SELECT spock.repset_add_all_tables('default', ARRAY['public']);
    ```

    If you are working in a schema other than `public`, adjust the schema
    name accordingly.

### On Node 2 (n2)

Follow these steps to create the node definition, add tables, and create
the subscription.

1. Create the node definition with the following command:

    ```sql
    SELECT spock.node_create(
        node_name := 'n2',
        dsn := 'host=<n2_ip_address> port=<n2_port> dbname=<db_name>'
    );
    ```

2. Add tables to the default replication set with this command:

    ```sql
    SELECT spock.repset_add_all_tables('default', ARRAY['public']);
    ```

3. Create the subscription from n2 to n1 with these commands:

    ```sql
    SELECT spock.sub_create(
        subscription_name := 'sub_n2_n1',
        provider_dsn := 'host=<n1_ip_address> port=<n1_port> dbname=<db_name>'
    );

    SELECT spock.sub_wait_for_sync('sub_n2_n1');
    ```

### On Node 1 (n1)

Create the reverse subscription from n1 to n2 with the following commands:

```sql
SELECT spock.sub_create(
    subscription_name := 'sub_n1_n2',
    provider_dsn := 'host=<n2_ip_address> port=<n2_port> dbname=<db_name>'
);

SELECT spock.sub_wait_for_sync('sub_n1_n2');
```

### On Both Nodes (n1 and n2)

To ensure DDL statements are automatically replicated across your cluster,
run these commands on both nodes.

In the following example, the `ALTER SYSTEM` commands enable automatic
DDL replication:

```sql
ALTER SYSTEM SET spock.enable_ddl_replication = on;
ALTER SYSTEM SET spock.include_ddl_repset = on;
SELECT pg_reload_conf();
```

If DDL replication is already on in your session, each `ALTER SYSTEM`
command prints `WARNING: This DDL statement will not be replicated.` The
warning is expected; `ALTER SYSTEM` changes only the node it runs on.

These settings enable the following features:

- Automatic replication of DDL statements through the `default_insert_only`
    replication set.
- Automatic addition of new tables to replication sets; tables with
    primary keys are added to the default set, and tables without primary
    keys are added to the default_insert_only set.

## Verifying the Cluster

On each node, use the following commands to verify that nodes are properly
configured. The examples use psql's expanded display; turn it on with `\x`
before you run them.

In the following example, the `SELECT` command displays the configured
nodes:

```sql
SELECT * FROM spock.node;
```

Expected output:

```
postgres=# SELECT * FROM spock.node;
-[ RECORD 1 ]----
node_id   | 26863
node_name | n2
location  |
country   |
info      |
-[ RECORD 2 ]----
node_id   | 49708
node_name | n1
location  |
country   |
info      |
```

Then, use the following command to verify that subscriptions are active
and replicating.

In the following example, the `SELECT` command displays the subscription
status:

```sql
SELECT * FROM spock.sub_show_status();
```

Expected output:

```
postgres=# SELECT * FROM spock.sub_show_status();
-[ RECORD 1 ]-----+--------------------------------------------
subscription_name | sub_n1_n2
status            | replicating
provider_node     | n2
provider_dsn      | host=192.168.105.11 port=5432 dbname=postgres
slot_name         | spk_postgres_n2_sub_n1_n2
replication_sets  | {default,default_insert_only,ddl_sql}
forward_origins   |
```

The `status` field should display `replicating`.

## Testing Replication

Perform a simple replication test using the following steps.

!!! note

    For tables that both nodes write to, use a
    [Snowflake sequence](managing/snowflake.md) for the key. A sequence added
    to a replication set replicates only from the node where you add it, here
    n1 to n2, so if both nodes insert for long enough, n1 reaches values that
    n2 has already used. This test uses a replicated sequence because it's
    quicker to set up. Spock also replicates sequence values in batches, so
    the `id` that n2 assigns can be higher than the expected output shows.

1. On n1, create a test table with the following commands:

    ```sql
    CREATE TABLE test (
        id SERIAL PRIMARY KEY,
        message TEXT
    );

    INSERT INTO test (message) VALUES ('Hello from n1');
    ```

    Then add the table's sequence to the replication set, so that n2 starts
    from n1's sequence values. Automatic DDL replication adds the `test` table
    to a replication set, but not the sequence that `SERIAL` creates; without
    this command, the insert in step 3 fails with a duplicate key error:

    ```sql
    SELECT spock.repset_add_seq('default', 'test_id_seq', true);
    ```

2. On n2, verify the table exists and contains the data with this query:

    ```sql
    SELECT * FROM test;
    ```

    Expected output:

    ```
    postgres=# SELECT * FROM test;
    -[ RECORD 1 ]------
    id      | 1
    message | Hello from n1
    ```

3. Before you insert on n2, check that n2 has received the sequence; the
    following query on n2 should return `t` in the `is_called` column. If it
    returns `f`, wait a few seconds and run it again:

    ```sql
    SELECT last_value, is_called FROM test_id_seq;
    ```

    Then, on n2, insert a new row with the following command:

    ```sql
    INSERT INTO test (message) VALUES ('Hello from n2');
    ```

4. On n1, verify both rows are present with this query:

    ```sql
    SELECT * FROM test;
    ```

    Expected output:

    ```
    postgres=# SELECT * FROM test;
    -[ RECORD 1 ]------
    id      | 1
    message | Hello from n1
    -[ RECORD 2 ]------
    id      | 2
    message | Hello from n2
    ```

Both messages should appear on both nodes, confirming that bidirectional
replication is working.

## Troubleshooting

If you encounter issues, review the following common problems and
solutions.

- If a subscription stays `initializing` or `down` and the provider's log shows
  `library "spock_output" may not be used as an output plugin`, add
  `spock_output` to `output_plugin_libraries` on every node; see
  [Configuring PostgreSQL for Spock Replication](#configuring-postgresql-for-spock-replication).
- If replication doesn't start, check the `pg_hba.conf` entries and make sure
  the nodes can connect to each other.
- If a subscription is stuck initializing, verify that
  `max_replication_slots` and `max_wal_senders` are set to sufficient values.
  A subscription that is synchronizing needs a second slot and walsender on
  the provider in addition to those held by its apply stream; see
  [Sizing Postgres Resources for Spock](sizing.md).
- If DDL isn't replicating, confirm that the automatic DDL replication
  settings are enabled on both nodes.
- If an error isn't clear, review the PostgreSQL logs for detailed error
  messages.

For more information, see the following resources:

- The [Using Advanced Configuration Options](configuring.md)
  document describes conflict resolution settings and other configuration
  parameters.
- The [Function List](spock_functions/index.md) document describes the Spock
  functions for monitoring and managing replication.
- The [Using Automatic DDL Replication](managing/spock_autoddl.md) document
  explains how to control automatic DDL replication.
