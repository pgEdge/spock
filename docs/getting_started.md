# Creating a Spock Cluster: End-to-End Installation Guide

This guide walks you through installing Spock and creating a two-node
active-active replication cluster.

Before you begin, ensure you have the following prerequisites:

- Two nodes (physical or virtual machines) with network connectivity.
- Administrative access to both nodes.
- Basic familiarity with PostgreSQL and command-line operations.

## Overview

The installation process follows these steps:

1. [Preparing Each Node](#preparing-each-node).
2. [Adding the pgEdge Repository](#adding-the-pgedge-repository).
3. [Requesting and Installing a Certificate](#requesting-and-installing-a-certificate).
4. [Installing Postgres and Spock](#installing-postgres-and-spock), or
   [Installing from Source](#installing-from-source-alternative-path).
5. [Configuring PostgreSQL for Spock Replication](#configuring-postgresql-for-spock-replication).
6. [Creating the Spock Extension](#creating-the-spock-extension).
7. [Creating Nodes and Configuring Replication](#creating-nodes-and-configuring-replication),
   including automatic DDL replication.
8. [Verifying the Cluster](#verifying-the-cluster).
9. [Testing Replication](#testing-replication).

## <a name="install-pgedge-enterprise-postgres-recommended-path"></a>Installing pgEdge Enterprise Postgres (Recommended Path)

This section describes how to install pgEdge Enterprise Postgres with
Spock on each node from the pgEdge repository.

### Preparing Each Node

Before you configure the repository, make sure that the node has no
community Postgres packages installed. If the PostgreSQL Global Development
Group (PGDG) repository is configured, disable it; PGDG packages share file
paths with pgEdge packages.

On Enterprise Linux, also enable the EPEL and CodeReady Builder (CRB)
repositories. The commands differ for each distribution; see
[Configuring the Repository](https://docs.pgedge.com/enterprise/el/configure-repo/)
in the pgEdge Enterprise Postgres documentation. For example, on Rocky Linux
or AlmaLinux:

```bash
sudo dnf install -y epel-release
sudo dnf config-manager --set-enabled crb
```

On Ubuntu or Debian, install the prerequisites:

```bash
sudo apt-get update
sudo apt-get install -y curl gnupg2 lsb-release
```

### Adding the pgEdge Repository

!!! hint

    To download from the pgEdge repository, you must have a
    [client certificate](https://docs.pgedge.com/enterprise/#obtaining-and-installing-a-repository-certificate);
    each node must register for its own certificate before it can install
    packages.

On each node, install the pgEdge repository package. The package also
installs `pgedge-subscription-manager`, and it leaves the repository
disabled until you install a certificate.

For RHEL/Rocky Linux/AlmaLinux:

```bash
sudo dnf install -y https://downloads.pgedge.com/reporpm/pgedge-release-latest.noarch.rpm
```

For Ubuntu/Debian:

```bash
curl -fsSL -o /tmp/pgedge-release.deb https://downloads.pgedge.com/repodeb/pgedge-release_latest_all.deb
sudo dpkg -i /tmp/pgedge-release.deb && rm -f /tmp/pgedge-release.deb
```

### Requesting and Installing a Certificate

On each node, the following command creates the node's private key and a
certificate request, `client.csr`, in `/etc/pki/pgedge` on Enterprise Linux or
`/etc/pgedge` on Ubuntu and Debian:

```bash
sudo pgedge-subscription-manager register-system
```

Email only the `client.csr` file to pgEdge support at
[support@pgedge.com](mailto:support@pgedge.com), never the private key. Include:

- your organization's name and customer ID.
- whether you need a trial (30 days) or a subscription.
- how long the node needs access.

Each node needs its own certificate. To request several in one email, rename
each request to identify its node, such as `n1-client.csr`. pgEdge replies
with a `client.crt` file for each request.

Copy each node's `client.crt` to that node. Then, the following command
checks that the certificate matches the node's key, installs the
certificate, and enables the pgEdge repository:

```bash
sudo pgedge-subscription-manager install /path/to/client.crt
```

To confirm that the certificate is installed, use the following command:

```bash
sudo pgedge-subscription-manager status
```

### Installing Postgres and Spock

After the repository is enabled, install your preferred PostgreSQL version.
The examples use PostgreSQL 18. If you switch to 15, 16, 17, or 19, update
every versioned package, path, and service name in the snippets below.

For RHEL/Rocky Linux/AlmaLinux:

```bash
sudo dnf install -y pgedge-postgresql18-server pgedge-postgresql18-contrib pgedge-spock50_18
```

For Ubuntu/Debian:

```bash
sudo apt-get install -y pgedge-postgresql-18 pgedge-postgresql-18-spock50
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

1. Download PostgreSQL source code from the [Postgres project](https://www.postgresql.org/ftp/source/)
    and navigate to the source directory.

2. Clone the Spock repository with the following command:

    ```bash
    git clone --branch v5_STABLE https://github.com/pgEdge/spock.git
    ```

3. Apply every patch for your PostgreSQL major version from
    `spock/patches/<version>`, in order. In the following example, the command
    applies the PostgreSQL 18 patches:

    ```bash
    for p in spock/patches/18/*.diff; do patch -p1 < "$p"; done
    ```

4. Configure, build, and install PostgreSQL as described in the
    [Postgres documentation](https://www.postgresql.org/docs/current/installation.html).

5. Add the directory that contains the `pg_config` file to your PATH with
    this command:

    ```bash
    export PATH=/path/to/pg/bin:$PATH
    ```

6. Install the jansson development package, which Spock's `spockctrl`
    utility needs. On Enterprise Linux, use the following command:

    ```bash
    sudo dnf install -y jansson-devel
    ```

    On Ubuntu and Debian, use the following command:

    ```bash
    sudo apt-get install -y libjansson-dev
    ```

7. Build and install Spock with the following commands:

    ```bash
    cd spock
    make
    make install
    ```

    If PostgreSQL is installed in a system directory, run `make install` with
    `sudo`.

Repeat the installation process on both nodes.

After building from source, use [initdb](https://www.postgresql.org/docs/18/app-initdb.html)
to initialize a PostgreSQL cluster on each node.

## Configuring PostgreSQL for Spock Replication

On each node, edit the `postgresql.conf` file and add the required
parameters to the end of the file.

In the following example, the parameters enable logical replication, load
the Spock extension, and turn on commit timestamps, which Spock requires to
resolve conflicts:

```ini
wal_level = logical
max_worker_processes = 10   # one per database on provider, one per node on subscriber
max_replication_slots = 10  # one per node on provider
max_wal_senders = 10        # one per node on provider
shared_preload_libraries = 'spock'
track_commit_timestamp = on
listen_addresses = '*'
output_plugin_libraries = 'pgoutput, test_decoding, spock_output'
```

!!! note

    Set `output_plugin_libraries` only if your server has that parameter - it
    was added to versions 15.19, 16.15, 17.11, 18.6, and later minor releases,
    and to PostgreSQL 19, by a 2026 security fix and, without `spock_output`,
    logical decoding fails, returning: `library "spock_output" may not be used
    as an output plugin`. The check runs every time decoding starts, so it stops
    established clusters after a minor-version upgrade too, and it applies to
    every node. On older releases the parameter does not exist and setting it
    stops the server from starting. See
    [Configuring Spock](configuring.md) for how to check.

!!! note

    - PostgreSQL 15-17: The `max_replication_slots` parameter controls
      both slots and replication origin states. Account for both when
      sizing (typically one origin per subscription).

    - PostgreSQL 18+: A new parameter `max_active_replication_origins`
      separately controls origin states. The default value is 10, which
      may be insufficient. Set the value to at least the number of
      subscriptions plus headroom.

After modifying `postgresql.conf`, restart PostgreSQL using your
OS-specific command.

In the following example, the `systemctl` commands restart and verify
the PostgreSQL service:

```bash
sudo systemctl restart postgresql-18
sudo systemctl status postgresql-18
```

Verify the service is active and running.

On each node, modify the [`pg_hba.conf`](https://www.postgresql.org/docs/18/auth-pg-hba-conf.html)
file to allow connections between the nodes.

Add entries for both regular and replication connections. Replace
`<node_1_IP_address>` and `<node_2_IP_address>` with your actual IP
addresses.

In the following example, the configuration entries allow connections
from both nodes:

```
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

Next, you will set up bidirectional replication between your two nodes.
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

Each node prints `WARNING: This DDL statement will not be replicated.` for the
second `ALTER SYSTEM` command. The warning is expected; `ALTER SYSTEM` changes
only the node it runs on, and the first command has already turned on DDL
replication.

These settings enable the following features:

- Automatic replication of DDL statements through the default replication
    set.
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

    Spock replicates sequence values in batches, so the `id` that n2
    assigns can be higher than the expected output shows. Instead of a
    replicated sequence, you can use a
    [Snowflake sequence](managing/snowflake.md) for the key.

1. On n1, create a test table with the following commands:

    ```sql
    CREATE TABLE test (
        id SERIAL PRIMARY KEY,
        message TEXT
    );

    INSERT INTO test (message) VALUES ('Hello from n1');
    ```

    Then add the table's sequence to the replication set, so both nodes
    assign unique keys. Automatic DDL replication adds the `test` table to a
    replication set, but not the sequence that `SERIAL` creates; without this
    command, the insert in step 3 fails with a duplicate key error:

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

3. On n2, insert a new row with the following command:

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

You should see both messages on both nodes, confirming bidirectional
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
