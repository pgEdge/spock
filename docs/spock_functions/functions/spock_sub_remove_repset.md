## NAME

`spock.sub_remove_repset()`

### SYNOPSIS

```sql
spock.sub_remove_repset(subscription_name name, replication_set name)
```

### DESCRIPTION

The `spock.sub_remove_repset()` function removes a replication set from a
subscription.

### ARGUMENTS

The function accepts the following arguments:

- `subscription_name` - The name of an existing subscription.
- `replication_set` - The name of the replication set to remove.

### EXAMPLE

In the following example, the `spock.sub_remove_repset()` function removes a
replication set named `test` from a subscription named `sub_n1_n2`:

```sql
postgres=# SELECT spock.sub_remove_repset('sub_n1_n2', 'test');
 sub_remove_repset
-------------------
 t
(1 row)
```
