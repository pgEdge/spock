## NAME

`spock.repset_add_table()`

### SYNOPSIS

spock.repset_add_table (
    set_name name,
    relation regclass,
    synchronize_data boolean,
    columns text[],
    row_filter text,
    include_partitions boolean
)

### RETURNS

    - true if the table was successfully added to the replication set.
    - The function raises an error instead of returning false if the table
      is already a member of the replication set or can't be added.

### DESCRIPTION

Adds a specific table to an existing Spock replication set.

This function allows fine-grained control over what data is replicated by
optionally specifying:

    - A subset of columns to replicate.
    - A row filter to restrict which rows are replicated.
    - Whether partitions of a partitioned table should also be included.

If synchronize_data is set to true, existing table data is copied to all
subscribers that are subscribed to this replication set. Otherwise, only
future changes are replicated.

When used with partitioned tables, include_partitions controls whether
child partitions are automatically included in the replication set.

This function writes metadata into the Spock catalogs and does not modify
PostgreSQL configuration.

Spock doesn't check for superuser privileges when you run this command;
access is controlled by privileges on schema `spock`. By default, only
superusers and the role that created the extension can use that schema.

### ARGUMENTS

set_name

    The name of an existing replication set.

relation

    The table to add, specified as a regclass (for example,
    'public.mytable').

synchronize_data

    If true, existing table data is synchronized to all
    subscribers. Default is false.

columns

    An optional list of column names to replicate. If NULL,
    all columns are replicated.

row_filter

    An optional SQL WHERE clause used to filter which rows
    are replicated.

include_partitions

    If true and the table is partitioned, all partitions are
    included automatically. Default is true.

### EXAMPLE

Each example assumes that `public.accounts` isn't yet a member of
`demo_repset`; adding a table that's already a member raises an error.

The following command adds a table named public.accounts to the demo_repset 
replication set with full replication:

    postgres=# SELECT spock.repset_add_table('demo_repset', 'public.accounts');
     repset_add_table
    ------------------
     t
    (1 row)

The following command adds a table named public.accounts to the demo_repset 
replication set, and synchronizes existing data:

    postgres=# SELECT spock.repset_add_table('demo_repset',
        'public.accounts',
        synchronize_data := true);
     repset_add_table
    ------------------
     t
    (1 row)

The following command adds only specific columns (id and balance) from the
public.accounts table to the demo_repset replication set, and filters the
rows:

    postgres=# SELECT spock.repset_add_table('demo_repset',
        'public.accounts',
        columns := ARRAY['id','balance'],
        row_filter := 'balance > 0');
     repset_add_table
    ------------------
     t
    (1 row)

**WARNING: Use caution when synchronizing data with a valid row filter.** Using
`synchronize_data=true` with a valid `row_filter` is usually a one-time
operation for a table. To change the filter, remove the table with
`spock.repset_remove_table()`, add it again with the new `row_filter`, and then
call `spock.sub_resync_table()` on each subscriber. By default,
`spock.sub_resync_table()` truncates the subscriber table with `CASCADE`, which
also empties every table that references it, directly or through a chain of
foreign keys, and Spock doesn't resynchronize those tables; rows that exist
only on the subscriber are also lost, so copy any you need to keep before you
resynchronize; see [spock.sub_resync_table](spock_sub_resync_table.md).
