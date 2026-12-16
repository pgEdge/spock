# spock.sub_resync_table

The `spock.sub_resync_table()` function resynchronizes one existing table.

## Synopsis

```sql
spock.sub_resync_table(subscription_name name, relation regclass, truncate boolean DEFAULT true)
```

## Description

The `spock.sub_resync_table()` function resynchronizes one existing table.

## Arguments

The function accepts the following arguments:

- `subscription_name` - The name of an existing subscription.
- `relation` - The name of an existing table, optionally schema qualified.
- `truncate` - When `true` (the default), Spock truncates the table before
  copying it. If you set `truncate` to `false`, the copy fails when the
  subscriber already has a row with the same key; Spock still marks the
  table as synchronized, so check the log.

!!! warning

    Spock truncates the table with `TRUNCATE ... CASCADE`. This also empties
    every table that references it through a foreign key, directly or through a
    chain of foreign keys, and Spock doesn't resynchronize those tables. Check
    the full chain of referencing tables before you resynchronize. Rows that
    exist only on the subscriber are lost, so copy any you need to keep before
    you resynchronize. With `truncate` set to `false`, Spock keeps those rows,
    so the table can still differ from the provider.

## Example

In the following example, the `spock.sub_resync_table()` function 
resynchronizes a table named `public.users` for a subscription named
`sub_n1_n2`:

```sql
SELECT spock.sub_resync_table('sub_n1_n2', 'public.users');
 sub_resync_table
------------------
 t
(1 row)
```
