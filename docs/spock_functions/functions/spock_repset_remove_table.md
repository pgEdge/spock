## NAME

`spock.repset_remove_table ()`

### SYNOPSIS

```sql
spock.repset_remove_table (
    set_name name,
    relation regclass,
    include_partitions boolean)
```

### RETURNS

- true if the table was successfully removed from the replication set.
- Raises an ERROR if the table is not a member of the replication set,
  or if the call has invalid parameters or insufficient privileges.

### DESCRIPTION

Removes a table from an existing Spock replication set.  After removal,
changes to this table will no longer be replicated to subscribers that
are subscribed to the replication set.

If the table is partitioned, the include_partitions argument controls
whether all child partitions are also removed from the replication set.

This function updates metadata stored in the Spock catalogs and does not
modify the PostgreSQL configuration.

Spock doesn't check for superuser privileges in this function. Any role with
`USAGE` on schema `spock` can call it; by default, only superusers have that
privilege.

### ARGUMENTS

The function accepts the following arguments:

- `set_name` - The name of an existing replication set.
- `relation` - The table to remove, specified as a regclass (for example,
  'public.mytable').
- `include_partitions` - If true and the table is partitioned, all partitions
  are also removed from the replication set. Default is true.

### EXAMPLE

Remove a table (public.users) from the default replication set:

```sql
postgres=# SELECT spock.repset_remove_table('default', 'public.users');
 repset_remove_table
---------------------
 t
(1 row)
```

Remove a partitioned table named public.sales_parent from the default
replication set without removing its partitions:

```sql
postgres=# SELECT spock.repset_remove_table('default',
'public.sales_parent',
include_partitions := false);
 repset_remove_table
---------------------
 t
(1 row)
```
