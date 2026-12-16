# Replication Set Management

Replication sets provide a mechanism to control which tables in the database
will be replicated and which actions on those tables will be replicated. Use
the following commands to create and manage replication sets.

| Command  | Description
|----------|-------------
| [spock.repset_create](functions/spock_repset_create.md) | Create a new replication set.
| [spock.repset_alter](functions/spock_repset_alter.md) | Modify an existing replication set.
| [spock.repset_drop](functions/spock_repset_drop.md) | Remove a replication set.
| [spock.repset_add_table](functions/spock_repset_add_table.md) | Adds a table to replication set.
| [spock.repset_add_all_tables](functions/spock_repset_add_all_tables.md) | Adds all tables in a given schema(s).
| [spock.repset_remove_table](functions/spock_repset_remove_table.md) | Remove a table from replication set.
| [spock.repset_add_seq](functions/spock_repset_add_seq.md) | Adds a sequence to a replication set.
| [spock.repset_add_all_seqs](functions/spock_repset_add_all_seqs.md) | Adds all sequences from the given schemas.
| [spock.repset_remove_seq](functions/spock_repset_remove_seq.md) | Remove a sequence from a replication set.
| [spock.sub_add_repset](functions/spock_sub_add_repset.md) | Adds a replication set to a subscriber.
| [spock.sub_remove_repset](functions/spock_sub_remove_repset.md) | Removes a replication set from a subscriber.

## Creating a Replication Set

To create a replication set with Spock, connect to the server with psql and
use the `spock.repset_create` command:

```sql
SELECT spock.repset_create(set_name, replicate_insert,
    replicate_update, replicate_delete, replicate_truncate)
```

Parameters include:

- `set_name` is the name of the replication set.

Use the four remaining parameters to specify the content type to replicate:

- when `replicate_insert` is `true`, `INSERT` statements are replicated; the
  default is `true`.
- when `replicate_update` is `true`, `UPDATE` statements are replicated; the
  default is `true`.
- when `replicate_delete` is `true`, `DELETE` statements are replicated; the
  default is `true`.
- when `replicate_truncate` is `true`, `TRUNCATE` statements are replicated;
  the default is `true`.

For example, the following command:

```sql
SELECT spock.repset_create('accts', true, true, true, false);
```

Adds a replication set named `accts` that replicates all statements except
`TRUNCATE` statements.

## Adding a Table to a Replication Set

To add a table to a replication set with Spock, connect to the server with
psql and invoke the `spock.repset_add_table` command:

```sql
SELECT spock.repset_add_table(set_name, relation, synchronize_data,
    columns, row_filter, include_partitions)
```

Parameters include:

- `set_name` is the name of an existing replication set.
- `relation` is the name or OID of the table to be added to the set. To add
  all of the tables in a schema, use `spock.repset_add_all_tables`.
- `synchronize_data` is a boolean value that instructs the server to
  synchronize table data on all related subscribers; the default is `false`.
- `columns` specifies a list of columns to replicate.
- use `row_filter` to provide a row filtering expression; this value defaults
  to `NULL`.
- `include_partitions` is a boolean value; specify `true` to include all
  partitions; the default is `true`.

For example, the following command:

```sql
SELECT spock.repset_add_table('accts', 'payables');
```

Adds a table named `payables` to a replication set named `accts`. Since no
columns are specified, all columns will be replicated.

## Removing a Table from a Replication Set

To remove a table from a replication set, connect to the server with psql
and invoke the `spock.repset_remove_table` command:

```sql
SELECT spock.repset_remove_table(set_name, relation)
```

Parameters include:

- `set_name` is the name of the replication set in which the table resides.
- `relation` is the name or OID of the table that will be removed.

For example, the following command:

```sql
SELECT spock.repset_remove_table('accts', 'payables');
```

Removes a table named `payables` from a replication set named `accts`.


## Replication Set Management Functions

The following functions are provided for managing replication sets:

### spock.repset_create

Use `spock.repset_create` to create a new replication set.

`spock.repset_create(set_name name, replicate_insert bool,
replicate_update bool, replicate_delete bool, replicate_truncate bool)`

Parameters:

- `set_name` is the unique name of the set.
- `replicate_insert` is `true` if `INSERT` statements are replicated; the default is `true`.
- `replicate_update` is `true` if `UPDATE` statements are replicated; the default is `true`.
- `replicate_delete` is `true` if `DELETE` statements are replicated; the default is `true`.
- `replicate_truncate` is `true` if `TRUNCATE` statements are replicated; the default is `true`.

### spock.repset_alter

Use `spock.repset_alter` to change the parameters of an existing replication
set.

`spock.repset_alter(set_name name, replicate_insert bool,
replicate_update bool, replicate_delete bool, replicate_truncate bool)`

Parameters:

- `set_name` is the name of an existing replication set that will be modified by this function.
- `replicate_insert` is `true` if `INSERT` statements are replicated; the default is `NULL`, which leaves the setting unchanged.
- `replicate_update` is `true` if `UPDATE` statements are replicated; the default is `NULL`, which leaves the setting unchanged.
- `replicate_delete` is `true` if `DELETE` statements are replicated; the default is `NULL`, which leaves the setting unchanged.
- `replicate_truncate` is `true` if `TRUNCATE` statements are replicated; the default is `NULL`, which leaves the setting unchanged.

### spock.repset_drop

Use `spock.repset_drop` to remove the specified replication set.

`spock.repset_drop(set_name name, ifexists bool)`

Parameters:

- `set_name` is the name of an existing replication set.
- `ifexists` tells Spock not to raise an error if the replication set does
  not exist when set to `true`; the default is `false`.

### spock.repset_add_table

Use `spock.repset_add_table` to add a table to a replication set.

`spock.repset_add_table(set_name name, relation regclass,
synchronize_data boolean, columns text[], row_filter text,
include_partitions boolean)`

Parameters:

- `set_name` is the name of an existing replication set.
- `relation` is the name or OID of the table to be added to the set.
- `synchronize_data` is `true` if the table data is to be synchronized on
  all subscribers which are subscribed to the specified replication set; the
  default is `false`.
- `columns` is the list of columns to replicate. Normally when all columns
  should be replicated, this will be set to `NULL` (the default).
- `row_filter` is a row filtering expression; the default is `NULL` (no
  filtering).
- `include_partitions` is `true` if all partitions of a partitioned table
  are added; the default is `true`.

!!! warning
    Use caution when synchronizing data with a valid row filter. Using
    `synchronize_data=true` with a valid `row_filter` is usually a one-time
    operation for a table. To change the filter, remove the table with
    `spock.repset_remove_table()`, add it again with the new `row_filter`, and
    then call `spock.sub_resync_table()` on each subscriber. By default,
    `spock.sub_resync_table()` truncates the subscriber table with `CASCADE`,
    which also empties every table that references it, directly or through a
    chain of foreign keys, and Spock doesn't resynchronize those tables; rows
    that exist only on the subscriber are also lost, so copy any you need to
    keep before you resynchronize; see
    [spock.sub_resync_table](functions/spock_sub_resync_table.md).

### spock.repset_add_all_tables

Use `spock.repset_add_all_tables` to add all tables in the specified schemas
to the replication set.

`spock.repset_add_all_tables(set_name name, schema_names text[],
synchronize_data boolean)`

Only existing tables are added; tables that will be created in the future
will not be added automatically.

Parameters:

- `set_name` is the name of an existing replication set.
- `schema_names` is an array of names of existing schemas from which tables
  should be added. - `synchronize_data` instructs Spock to synchronize the data
  of each newly added table, other than partitions, on all nodes which are
  subscribed to the given replication set when set to `true`; the default is
  `false`.

### spock.repset_remove_table

Use `spock.repset_remove_table` to remove a table from a replication set.

`spock.repset_remove_table(set_name name, relation regclass,
include_partitions boolean)`

Parameters:

- `set_name` is the name of an existing replication set.
- `relation` is the name or OID of the table to be removed from the set.
- `include_partitions` is `true` if all partitions of a partitioned table
  are removed; the default is `true`.

### spock.repset_add_seq

Use `spock.repset_add_seq` to add a sequence to a replication set.

`spock.repset_add_seq(set_name name, relation regclass,
synchronize_data boolean)`

Parameters:

- `set_name` is the name of an existing replication set.
- `relation` is the name or OID of the sequence to be added to the set.
- `synchronize_data` instructs Spock to synchronize the sequence value on
  all nodes which are subscribed to the given replication set when set to
  `true`; the default is `false`.

### spock.repset_add_all_seqs

Use `spock.repset_add_all_seqs` to add all sequences from the given schemas.

`spock.repset_add_all_seqs(set_name name, schema_names text[],
synchronize_data boolean)`

Only existing sequences are added; any sequences that will be created in the
future will not be added automatically.

Parameters:

- `set_name` is the name of an existing replication set.
- `schema_names` is an array of names of existing schemas from which tables
  should be added.
- `synchronize_data` specify `true` to synchronize the value of each newly
  added sequence; the default is `false`.

### spock.repset_remove_seq

Use `spock.repset_remove_seq` to remove a sequence from a replication set.

`spock.repset_remove_seq(set_name name, relation regclass)`

Parameters:

- `set_name` is the name of an existing replication set.
- `relation` is the name or OID of the sequence to be removed from the set.

You can view information about which table(s) is in which replication set by
querying the `spock.tables` view.

### spock.sub_add_repset

Use `spock.sub_add_repset` to add a replication set to a subscriber.

`spock.sub_add_repset(subscription_name name, replication_set name)`

Does not synchronize replication; only activates consumption of events.

Parameters:

- `subscription_name` is the name of an existing subscription.
- `replication_set` is the name of replication set to add.

### spock.sub_remove_repset

Use `spock.sub_remove_repset` to remove a replication set from a subscriber.

`spock.sub_remove_repset(subscription_name name, replication_set name)`

Parameters:

- `subscription_name` is the name of an existing subscription.
- `replication_set` is the name of replication set to remove.
