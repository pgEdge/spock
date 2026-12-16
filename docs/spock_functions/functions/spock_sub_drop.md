## NAME

spock.sub_drop()

### SYNOPSIS

```sql
spock.sub_drop (subscription_name name, ifexists boolean)
```

### RETURNS

A boolean value, although the function is declared to return `oid`, so
psql shows `1` (true) if the subscription was dropped, or `0` (false) if the
subscription did not exist and ifexists is true.

### DESCRIPTION

Disconnects and removes a subscription from the cluster.

This function terminates the replication connection for the specified
subscription and removes all associated metadata from the Spock catalogs. It
does not affect data that has already been replicated to the subscriber. On a
subscriber, the function also drops the subscription's slot on the provider; if
the provider can't be reached, it logs a WARNING and you drop the slot
manually.

If ifexists is set to false (default), an error is raised when the specified
subscription does not exist. If ifexists is true, the function returns
successfully without error.

Returns NULL if any argument is NULL.

Spock doesn't check for superuser privileges in this function. Any role with
`USAGE` on schema `spock` can call it; by default, only superusers have that
privilege.

### ARGUMENTS

The function accepts the following arguments:

- `subscription_name` - The name of the existing subscription to remove.
- `ifexists` - If true, do not raise an error when the subscription does not
  exist. Default is false.

### EXAMPLE

```sql
postgres=# SELECT spock.sub_drop('sub_n2_n1');
 sub_drop
----------
        1
(1 row)

postgres=# SELECT spock.sub_drop('sub_n2_n1', true);
 sub_drop
----------
        0
(1 row)
```
