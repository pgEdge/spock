# Automatic DDL Replication

The spock extension can automatically replicate DDL statements. To enable
automatic DDL replication, set the following parameters to `on`:

* `spock.enable_ddl_replication` enables replication of ddl statements through
  the `default_insert_only` replication set. Some DDL statements are
  intentionally not replicated (like `CREATE DATABASE`). Other DDL statements
  are replicated, but can lead to replication issues (like the `CREATE TABLE...
  AS...` statement). In the case of `CREATE TABLE... AS...`, the DDL statement
  is replicated before the table is added to the replication set, leading to
  potential data irregularities. Some DDL statements are replicated, but might
  potentially create an issue in a 3+ node cluster (ie. `DROP TABLE`).

* `spock.include_ddl_repset` enables spock to automatically add tables to
  replication sets at the time they are created on each node. Tables with a
  replica identity index go into `default`. Other tables go into
  `default_insert_only`. A table in a custom replication set keeps its
  membership when it gains a primary key. If it loses its replica identity
  index, Spock moves it to `default_insert_only` only if one of its sets
  replicates `UPDATE` or `DELETE`. This includes switching to
  `REPLICA IDENTITY FULL` or `NOTHING` while keeping the primary key.

  If the move is necessary and any membership has a row filter or a column
  list, AutoDDL rejects the `ALTER TABLE` statement. First move the table to
  an insert-only set with the required restrictions and check that the
  intended subscribers use that set. Then retry the statement.

  Setting a table to `unlogged` removes the table from replication.
  Detaching a partition will not remove a table from replication.

* `spock.allow_ddl_from_functions` (default `off`) enables spock to
  automatically replicate DDL statements that are called within functions.
  Leave `spock.allow_ddl_from_functions` set to `off` if each function is
  expected to execute on every node; Spock then replicates only top-level DDL
  statements. When set to `on`, tables created by DDL statements replicated
  from functions adhere to the same rule described for `include_ddl_repset`.
  If a table possesses a primary key or a replica identity index, it will be
  added into the `default` replication set; alternatively, they will be added
  to the `default_insert_only` replication set.

To completely block all DDL across the cluster (including DDL that would
otherwise be replicated automatically), use:

* `spock.deny_all_ddl` - a boolean value, default `false`. When set to `true`,
  Spock rejects any DDL statement executed on the node. This is useful as a
  guard during sensitive maintenance windows or while a node is being added
  or repaired. The setting can be changed by a superuser at runtime
  (`PGC_SUSET`); a server reload is not required.

It's best to set these parameters to `on` only when the database schema
matches exactly on all nodes - either when all databases have no objects, or
when all databases have exactly the same objects and all tables are added to
replication sets.

!!! info

    You can also use the `spock.replicate_ddl()` function to replicate DDL
    without enabling automatic DDL replication. The function executes the
    command string you pass locally and queues it for replication; Spock
    rejects any statement in the string that isn't DDL. The function doesn't
    enable automatic DDL replication for later statements.

During automatic DDL replication, Spock reports what happened to each DDL
statement. The following table describes each message:

| Message | Level | Meaning |
|---------|-------|---------|
| `DDL statement replicated.` | INFO | Spock replicated the DDL statement. To include these messages in the server log, set `log_min_messages` to `info`. |
| `DDL statement replicated, but could be unsafe.` | WARNING | Spock replicated the statement, but the statement might cause problems; for example, `CREATE TABLE ... AS ...`. |
| `This DDL statement will not be replicated.` | WARNING | Automatic DDL replication is on, but Spock doesn't replicate this statement, because the statement is unsupported or excluded on purpose. |
| `table 'test' was added to 'default' replication set.` | LOG | Spock added the new table to a replication set; Spock logs this message when `spock.include_ddl_repset` is on. |
| `table "test" has no replica identity while in a replication set that replicates UPDATE/DELETE; moving to "default_insert_only"` | WARNING | A table in a custom replication set lost its primary key or replica identity, so Spock moved the table to `default_insert_only`. |
| `table "test" gained a primary key while in a custom replication set; leaving membership unchanged` | NOTICE | Spock doesn't move a table in a custom replication set when the table gains a primary key; move the table yourself if needed. |

When `spock.enable_quiet_mode` is on, Spock logs the INFO and WARNING
messages about replicated DDL statements at the LOG level instead.
