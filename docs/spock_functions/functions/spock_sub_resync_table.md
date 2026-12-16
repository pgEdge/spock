## NAME

`spock.sub_resync_table()`

### SYNOPSIS

```sql
spock.sub_resync_table(subscription_name name, relation regclass, truncate boolean DEFAULT true)
```

### DESCRIPTION

The `spock.sub_resync_table()` function resynchronizes one existing table.

After the resynchronization is scheduled, the function compares the cached
`spock.node` row of the subscription's provider with the provider's own row.
If they differ, it raises a `WARNING` that suggests
[`spock.node_refresh_info()`](spock_node_refresh_info.md). The check does not
change `spock.node`, and a provider that cannot be reached for the check
produces a `WARNING` without failing the resynchronization.

### ARGUMENTS

The function accepts the following arguments:

- `subscription_name` - The name of an existing subscription.
- `relation` - The name of an existing table, optionally schema qualified.
- `truncate` - When `true` (the default), Spock truncates the table before
  copying it. If you set `truncate` to `false`, the copy fails when the
  subscriber already has a row with the same key, and Spock marks the
  table's sync as failed.

!!! warning

    When `truncate` is `true`, Spock truncates the table with `TRUNCATE ...
    CASCADE`. This also empties every table that references it through a
    foreign key, directly or through a chain of foreign keys, and Spock doesn't
    resynchronize those tables. Check the full chain of referencing tables
    before you resynchronize. Rows that exist only on the subscriber are lost,
    so copy any you need to keep before you resynchronize. With `truncate` set
    to `false`, Spock keeps those rows, so the table can still differ from the
    provider.

### EXAMPLE

In the following example, the `spock.sub_resync_table()` function
resynchronizes a table named `public.users` for a subscription named
`sub_n1_n2`:

```sql
postgres=# SELECT spock.sub_resync_table('sub_n1_n2', 'public.users');
 sub_resync_table
------------------
 t
(1 row)
```
