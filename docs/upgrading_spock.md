# Upgrading the Spock Extension

!!! note
    If you build the Spock extension from source, you can remove, build,
    and upgrade the Spock extension like you would any other 
    [Postgres extension](https://www.postgresql.org/docs/17/extend-extensions.html#EXTEND-EXTENSIONS-UPDATES).

If you're upgrading a secure production environment, shut down each node
sequentially and perform the following steps:

1. Pause schema changes across the cluster, and disable auto-DDL.
2. Stop the Postgres server.
3. Build the updated Spock binaries for your Postgres version.
4. Restart the Postgres server; when the new Spock library loads, Spock runs
   `ALTER EXTENSION spock UPDATE` automatically in each database that has the
   extension.
5. Use the psql command line to verify the Spock version in use and the node
   status.
6. After upgrading all of the nodes in your cluster, enable Auto-DDL on each
   node.

A detailed description of each step in the upgrade process is provided below.
If you're upgrading from Spock 5.0.x or 5.1.0, also read
[Upgrading from Spock 5.x to 6.0](#upgrading-from-spock-5x-to-60) before you
start.

## Upgrading from Spock 5.x to 6.0

You can upgrade a Spock 5.0.x or 5.1.0 cluster to 6.0 one node at a time,
without downtime. Spock 6.0 speaks replication protocol 5 and still accepts
protocol 4, which Spock 5.x speaks, so a 6.0 node can replicate to and from
5.x nodes while the cluster is mixed; features that need protocol 5 turn on
only when both sides of a subscription run 6.0.

Before you upgrade, check the following:

- Spock updates a node from 5.1.0 or any 5.0.x release when the node
  restarts with the 6.0 binaries; the update runs each upgrade script in
  order through 5.1.0, and then the 5.1.0 to 6.0.0 script (see
  [Restarting the Postgres Server](#restarting-the-postgres-server)).
- On a server whose PostgreSQL release has the `output_plugin_libraries`
  parameter, add `spock_output` to `output_plugin_libraries` on every node,
  physical standbys included, or logical decoding fails. Keep the plugins
  already in the list; the default is `'pgoutput, test_decoding'`. Don't set
  the parameter on a server that doesn't have it; see
  [Configuring Spock](configuring.md).
- Direct DDL against the `spock` and `snowflake` schemas, such as
  `CREATE INDEX` on a `spock` table, now raises an error while
  `spock.enable_ddl_replication` is on (the default is off). A procedure that
  needs it must first run `SET spock.enable_ddl_replication = off` in its
  session.
- On PostgreSQL 17 and later, the update turns on the `failover` flag for the
  existing Spock slots so that native slot synchronization copies them to
  standbys, but it skips any slot in use at that moment. After the update,
  check the slots on each primary; see
  [Upgrading Spock to 6.0.0](logical_slot_failover.md#upgrading-spock-to-600).

The [release notes](spock_release_notes.md) list every catalog change the
update makes.

### Upgrading from a 6.0.0 Beta

A node that runs 6.0.0 beta 2 has the same catalog as 6.0.0; install the new
binaries and restart the node, as described below. No `ALTER EXTENSION` is
needed, because the extension version is already `6.0.0`. Update a node that
runs beta 1 to beta 2 first, as the
[beta 2 release notes](https://github.com/pgEdge/spock/blob/v6.0.0-beta.2/docs/spock_release_notes.md)
describe, or rebuild the node.

## Disabling Auto-DDL

Before stopping a node, disable DDL replication on it. Turning Auto-DDL off
doesn't block DDL; a schema change that runs while it is off applies only to
the node it runs on, and the nodes' schemas then differ. Pause schema changes
across the cluster until you turn Auto-DDL back on after the last node is
upgraded. You can check the current value with
`SHOW spock.enable_ddl_replication;`; the default is `off`. Connect to each
node and run:

```sql
ALTER SYSTEM SET spock.enable_ddl_replication = off;
SELECT pg_reload_conf();
```

If DDL replication is on in your session, the command prints
`WARNING: This DDL statement will not be replicated.`; the warning is
expected, because `ALTER SYSTEM` changes only the node it runs on. Use
`ALTER SYSTEM` again to turn DDL replication back on after the upgrade.
A value set with `ALTER SYSTEM` is stored in `postgresql.auto.conf` and
overrides `postgresql.conf`, so changing `postgresql.conf` alone wouldn't
turn it back on.

!!! warning
    This step is essential if old and new versions are incompatible.

## Stopping the Postgres Server

Before upgrading the Spock binary, stop the Postmaster on the server that
you're working on. Run `pg_ctl` as the user that owns the data directory;
with `sudo`, give its full path, because `sudo` resets `PATH`:

```bash
pg_ctl -D /path/to/data1 stop -m fast
```

!!! warning
    This step is essential if old and new versions are incompatible.

## Building the New Spock Binaries

Before building the extension, you'll need to obtain updated Spock source
code. If you regularly build the Spock extension from source code (available
at https://github.com/pgEdge/spock), use git to obtain an updated source set;
then build it. Make sure the `pg_config` for the Postgres installation that
you're upgrading is first in your `PATH`
(`export PATH=/path/to/pg/bin:$PATH`). Pass the same `PG_CONFIG` to `make`
and `make install`; an exported `PG_CONFIG` otherwise overrides the one on
your `PATH` for `make`, and `sudo` resets `PATH` for `make install`:

```bash
cd /path/to/spock
make clean PG_CONFIG=$(command -v pg_config)
make PG_CONFIG=$(command -v pg_config)
sudo make install PG_CONFIG=$(command -v pg_config)
```

If you install Spock from pgEdge packages instead, install the package for the
new Spock version and your Postgres version (for example, the Spock 6
packages in place of the Spock 5 packages; see
[Getting Started](getting_started.md)).

The installation copies the following files:

- `spock.so` to `$(pg_config --pkglibdir)/`.
- `spock.control` to `$(pg_config --sharedir)/extension/`.
- the `spock--6.0.0.sql` install script and the upgrade scripts, such as
  `spock--5.1.0--6.0.0.sql`, to `$(pg_config --sharedir)/extension/`.

Next, you should verify that the updated Spock files are installed. You can
use the following commands to confirm the version update.

Check the library timestamp:

```bash
ls -l $(pg_config --pkglibdir)/spock.so
```

Check the control file:

```bash
ls -l $(pg_config --sharedir)/extension/spock.control
```

Check that an upgraded .sql file exists; for example:

```bash
ls -l $(pg_config --sharedir)/extension/spock--5.1.0--6.0.0.sql
```

Check that no direct 5.0.x to 6.0.0 script is left from an earlier
installation; this command should report that no such file exists:

```bash
ls $(pg_config --sharedir)/extension/spock--5.0.*--6.0.0.sql
```

Spock 6.0 ships no such script, and `make install` removes them, but a
package does not remove one that a source installation left in the same
PostgreSQL. If one is there, delete it: PostgreSQL would take it as a
shorter update path and skip 5.1.0.

## Restarting the Postgres Server

Then, use pg_ctl to start the Postgres postmaster process, again as the
user that owns the data directory:

```bash
pg_ctl -D /path/to/data1 start
```

When the server starts, Spock's manager worker for each database compares
the installed extension version with the library's version and, when they
differ, runs `ALTER EXTENSION spock UPDATE`. The manager doesn't do this on a
standby, which gets the change from its primary. You can also run
`ALTER EXTENSION spock UPDATE;` yourself in each database.


## Verifying the Extension Upgrade

After building the extension, you can verify the version of the extension that
is in use and the state of your replication cluster.  Use the psql command
line to invoke the commands that follow.

Connect to the database with psql:

```bash
psql -U postgres -d database_name -p port_number
```

Verify the Spock version that is in use:

```sql
SELECT extname, extversion FROM pg_extension WHERE extname = 'spock';
```

Then, verify that the node is replicating. Check that subscriptions are 
active with the following commands:

```sql
SELECT sub_name, sub_enabled, sub_slot_name, sub_replication_sets
FROM spock.subscription;
```

Check the replication slots:

```sql
SELECT slot_name, active, restart_lsn FROM pg_replication_slots;
```

Check the node status:

```sql
SELECT * FROM spock.node;
```

## Enabling Auto-DDL on Each Node

After upgrading all of the nodes in your cluster, connect to each node with
psql and enable DDL replication:

```sql
ALTER SYSTEM SET spock.enable_ddl_replication = on;
SELECT pg_reload_conf();
```

You don't need to restart the server, because a reload applies the change. The
reload doesn't change a session that ran `SET spock.enable_ddl_replication =
off`; that session keeps its own value. Reconnect such sessions, or run `RESET
spock.enable_ddl_replication;` in them, before you resume schema changes. Then,
in a new session, run `SHOW spock.enable_ddl_replication;` and confirm that it
returns `on`; a role or database setting that turns it off applies again after
a reconnect or `RESET`, so remove that setting if you find one.

## Final Verification

After performing the steps listed above on each server in the cluster, use
the following command to verify the replication status of each node:

```sql
SELECT application_name, state, sync_state, write_lag, flush_lag, replay_lag
FROM pg_stat_replication;
```

You should confirm that:

- every node reports the new Spock version (for example, `6.0.0`) in the
  `extversion` query above.
- replication lag is minimal or zero.
- no errors appear in PostgreSQL or Spock logs.




