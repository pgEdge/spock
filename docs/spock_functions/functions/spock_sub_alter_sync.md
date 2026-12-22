## NAME

`spock.sub_alter_sync()`

### SYNOPSIS

```sql
spock.sub_alter_sync(subscription_name name, truncate boolean DEFAULT false)
RETURNS boolean
```

### DESCRIPTION

The `spock.sub_alter_sync()` function synchronizes all unsynchronized tables in
all sets in a single operation. The function copies and synchronizes tables one
by one. The function does not wait for completion before returning to the
caller; use `spock.sub_wait_for_sync()` to wait for completion. The function
doesn't apply the subscription's `skip_schema` list.

### ARGUMENTS

The function accepts the following arguments:

- The `subscription_name` argument specifies the name of an existing
  subscription.
- The `truncate` argument accepts a boolean value; when set to `true`,
  the function truncates tables before copying, and the default value
  is `false`.

!!! warning

    When `truncate` is `true`, Spock truncates each table with
    `TRUNCATE ... CASCADE`. This also empties every table that references it
    through a foreign key, directly or through a chain of foreign keys, and
    Spock doesn't resynchronize those tables.

### EXAMPLE

In the following example, the `spock.sub_alter_sync()` function synchronizes
all unsynchronized tables for a subscription named `sub_n1_n2`:

```sql
postgres=# SELECT spock.sub_alter_sync('sub_n1_n2', true);
 sub_alter_sync
----------------
 t
(1 row)
```
