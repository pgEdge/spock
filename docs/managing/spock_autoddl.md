# Automatic DDL Replication

The spock extension can automatically replicate DDL statements. To enable
automatic DDL replication, set the following parameters to `on`:

* `spock.enable_ddl_replication` enables replication of ddl statements
  through the `default_insert_only` replication set. Some DDL statements are
  intentionally not replicated (like `CREATE DATABASE`). Other DDL statements
  are replicated, but can lead to replication issues (like the
  `CREATE TABLE... AS...` statement). In the case of `CREATE TABLE... AS...`,
  the DDL statement is replicated before the table is added to the
  replication set, leading to potential data irregularities. Some DDL
  statements are replicated, but might potentially create an issue in a 3+
  node cluster (ie. `DROP TABLE`).

* `spock.include_ddl_repset` enables spock to automatically add tables to
  replication sets at the time they are created on each node. Tables with a
  primary key or a replica identity index will be added to the `default`
  replication set, and other tables will be added to the
  `default_insert_only` replication set. Altering a table to add or remove a
  primary key will also modify which replication set the table is a member
  of, even when the table is in a custom replication set. Setting a table to
  `unlogged` removes the table from replication.
  Detaching a partition will not remove a table from replication.

* `spock.allow_ddl_from_functions` enables spock to automatically replicate
  DDL statements that are called within functions. Leave
  `spock.allow_ddl_from_functions` set to `off` (the default) if each function
  is expected to execute on every node. When set to `on`, tables created by
  statements replicated from functions follow the same rule described for
  `include_ddl_repset`: if a table has a primary key or a replica identity
  index, Spock adds it to the `default` replication set; otherwise, Spock
  adds it to the `default_insert_only` replication set.

It's best to set these parameters to `on` only when the database schema
matches exactly on all nodes - either when all databases have no objects, or
when all databases have exactly the same objects and all tables are added to
replication sets.

!!! info

    You can also use the `spock.replicate_ddl()` function to replicate a
    single DDL command. The function executes the command locally and queues
    it for replication; it doesn't enable automatic DDL replication.

During automatic DDL replication, Spock reports what happened to each DDL
statement. The following table describes each message:

| Message | Level | Meaning |
|---------|-------|---------|
| `DDL statement replicated.` | INFO | Spock replicated the DDL statement. To include these messages in the server log, set `log_min_messages` to `info`. |
| `DDL statement replicated, but could be unsafe.` | WARNING | Spock replicated the statement, but the statement might cause problems; for example, `CREATE TABLE ... AS ...`. |
| `This DDL statement will not be replicated.` | WARNING | Automatic DDL replication is on, but Spock doesn't replicate this statement, because the statement is unsupported or excluded on purpose. |
| `table 'test' was added to 'default' replication set.` | LOG | Spock added the new table to a replication set; Spock logs this message when `spock.include_ddl_repset` is on. |

