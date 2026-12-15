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
  copying it. If you set `truncate` to `false`, conflicts between existing
  rows and newly arriving rows may cause errors.

!!! warning

    Spock truncates the table with `TRUNCATE ... CASCADE`. This also empties
    every table that has a foreign key referencing this table. Check for
    referencing tables before you resynchronize, or set `truncate` to
    `false`.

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
