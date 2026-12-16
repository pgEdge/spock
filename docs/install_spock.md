# Installing and Configuring the Spock Extension

The Spock extension can be installed with pgEdge Postgres packages or
built from source. pgEdge Postgres deployments provide a simplified
upgrade path that allows you to take advantage of important new features
quickly and easily.

Spock is open-source, with code available for review at
[GitHub](https://github.com/pgEdge).

!!! warning

    Spock uses files stored in the `spock` schema to provide replication
    functionality. Do not delete, create, or modify files in the `spock`
    schema directly; use Spock functions and procedures to manage
    replication.

For step-by-step instructions for creating a two-node cluster, see
[Getting Started](getting_started.md).


## Installing Spock with pgEdge Enterprise Postgres

The latest Spock extension is automatically installed with any
[pgEdge Enterprise Postgres](https://docs.pgedge.com/enterprise) installation.
A pgEdge deployment provides quick and easy access to the following features:

- the latest minor version of your preferred Postgres version.
- Spock [functions and procedures](spock_functions/index.md).
- [ACE consistency monitoring](https://docs.pgedge.com/platform/ace).
- [Snowflake sequences](https://docs.pgedge.com/platform/snowflake).
- [pgBackRest](https://docs.pgedge.com/platform/managing/pgbackrest) for
  simplified backup and restore capabilities.
- [LOLOR](https://docs.pgedge.com/lolor/v1-2-2/) large object support.
- management tools for your active-active distributed cluster.


## Building the Extension from Source

Spock is available as an [open-source project](https://github.com/pgEdge/spock) 
that you can build from source code distributed at the GitHub project page.
The Spock extension must be built on a version-specific build of Postgres
that is patched to provide hooks so `spock` can access the Postgres engine.

Before you build, install `git`, `patch`, the Postgres build tools
(`bison`, `flex`, and `pkg-config`), and the jansson development package,
which Spock's `spockctrl` utility needs. On Enterprise Linux 9,
`jansson-devel` is in the CRB repository, so the following command enables it
for the install:

```bash
sudo dnf install -y --enablerepo=crb jansson-devel bison flex patch git
```

On Ubuntu and Debian, use the following command:

```bash
sudo apt-get install -y libjansson-dev pkg-config bison flex patch git
```

To patch the Postgres source code, download the source code from the
[Postgres project](https://www.postgresql.org/ftp/source/), and move into
the source directory. Then, clone the `spock` directory:

```bash
git clone --branch v5_STABLE https://github.com/pgEdge/spock.git
```

Then, apply every patch for your PostgreSQL major version from the
`spock/patches/<version>` directory, in the numeric order of their prefixes.
In the following example, the command applies the PostgreSQL 18 patches:

```bash
for p in spock/patches/18/*.diff; do patch -p1 < "$p"; done
```

After applying version-specific patches, you can configure, `make`, and
`make install` the Postgres server as described in the 
[Postgres documentation](https://www.postgresql.org/docs/current/installation.html).
When the build completes, add the directory that contains your `pg_config`
file to your `PATH` variable:

```bash
export PATH=/path/to/pg/bin:$PATH
```

Then, move into the `spock` directory, and use a build process much like
any other Postgres extension. If Postgres is installed in a directory that
you can't write to, run `make install` with `sudo`; because `sudo` resets
`PATH`, pass `PG_CONFIG` to it:

```bash
cd spock
make
sudo make install PG_CONFIG=$(command -v pg_config)
```


## Configuring Postgres for Spock Replication

After installing Postgres on each node that will host a spock instance, use
[initdb](https://www.postgresql.org/docs/18/app-initdb.html) to initialize
a Postgres cluster. After initializing the cluster, you can connect with
psql, and query the server for file locations and cluster details:

```sql
$ sudo -u postgres psql -U postgres -p 5432
psql (18.1)
Type "help" for help.

postgres=# SHOW data_directory;
SHOW config_file;
SHOW hba_file;

     data_directory     
------------------------
 /var/lib/pgsql/18/data
(1 row)

              config_file               
----------------------------------------
 /var/lib/pgsql/18/data/postgresql.conf
(1 row)

              hba_file              
------------------------------------
 /var/lib/pgsql/18/data/pg_hba.conf
(1 row)
```

Then, use your choice of editor to update the `postgresql.conf` file, adding
required Postgres parameters to the end of the file:

```sql
wal_level = logical
max_worker_processes = 10
max_replication_slots = 10
max_wal_senders = 10
shared_preload_libraries = 'spock'
track_commit_timestamp = on
output_plugin_libraries = 'pgoutput, test_decoding, spock_output'
```

Set `output_plugin_libraries` only if your server supports that parameter. The
parameter was added to versions 15.19, 16.15, 17.11, 18.6, 19.0 (and later
minor releases) by a 2026 security fix. Without `spock_output`, logical
decoding fails, returning: `library "spock_output" may not be used as an output
plugin`. The check runs every time decoding starts, so it stops established
clusters after a minor-version upgrade too, and it applies to every node. On
older releases the parameter does not exist and setting it stops the server
from starting. See [Configuring Spock](configuring.md) for how to check.

Note on replication origin states:

- PostgreSQL 15-17: The `max_replication_slots` parameter controls both the
  number of replication slots and the number of replication origin states;
  when sizing this parameter, account for both slots and origins (typically
  one origin per subscription).
- PostgreSQL 18+: A new parameter `max_active_replication_origins` was
  introduced to separately control the number of replication origin states;
  the default value is 10, which may be insufficient for clusters with many
  subscriptions; set this to at least the number of subscriptions plus some
  headroom (similar sizing to `max_replication_slots`).

After modifying the Postgres parameters, restart the Postgres server. For a
source build, use `pg_ctl -D /path/to/data restart`; for a packaged
installation, use your OS-specific command:

```bash
$ sudo systemctl restart postgresql-18
$ sudo systemctl status postgresql-18
● postgresql-18.service - PostgreSQL 18 database server
     Loaded: loaded (/usr/lib/systemd/system/postgresql-18.service; enabled; preset: disabled)
     Active: active (running) since Wed 2026-02-11 11:44:11 EST; 7s ago
```

Then, connect to the psql command line, and create the spock extension:

```sql
postgres=# CREATE EXTENSION spock;
CREATE EXTENSION
postgres=#
```

On each node that will host spock, modify the [`pg_hba.conf`
file](https://www.postgresql.org/docs/current/auth-pg-hba-conf.html) and
allow connections between `n1` and `n2`. The following snippet is provided
as an example only, and is not recommended for a production system as it
will open your system for connection from any client:

```sql
host    all          all          <node_1_IP_address>/32    trust
host    all          all          <node_2_IP_address>/32    trust

host    replication  all          <node_1_IP_address>/32    trust
host    replication  all          <node_2_IP_address>/32    trust
```

### Creating a Replication Scenario

After configuring the nodes, connect to the psql command line of the first
provider node, and use the `spock.node_create` command to create the
provider node:

```sql
SELECT spock.node_create(
    node_name := 'provider1',
    dsn := 'host=providerhost port=5432 dbname=db'
);
```

Then, add the tables in the `public` schema to the `default` replication
set:

```sql
SELECT spock.repset_add_all_tables('default', ARRAY['public']);
```

Once the provider node is configured, you can add subscribers. First,
create the subscriber node:

```sql
SELECT spock.node_create(
    node_name := 'subscriber1',
    dsn := 'host=thishost port=5432 dbname=db'
);
```

Then, create the subscription which will start synchronization and
replication on the subscriber node:

```sql
SELECT spock.sub_create(
    subscription_name := 'subscription1',
    provider_dsn := 'host=providerhost port=5432 dbname=db'
);

SELECT spock.sub_wait_for_sync('subscription1');
```
