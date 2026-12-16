## NAME

spock.sub_add_repset()

### SYNOPSIS

```sql
spock.sub_add_repset (subscription_name name, replication_set name)
```

### RETURNS

- true if the replication set was successfully added.

- false if the replication set is already attached to the subscription;
  the function changes nothing.

- Raises an ERROR if the subscription does not exist, or the call has
  invalid parameters or insufficient privileges. The function doesn't
  check that the replication set exists on the provider.

### DESCRIPTION

Adds a replication set to an existing subscription.

This function modifies a subscription to begin receiving changes from an
additional replication set on the provider node. The subscription will start
consuming events from the newly added replication set immediately.

This operation does not perform data synchronization. It only activates the
consumption of future events from the replication set. If you need to
synchronize existing data from the replication set, you must handle that
separately.

This function writes metadata into the Spock catalogs.

Returns NULL if any argument is NULL.

Spock doesn't check for superuser privileges in this function. Any role with
`USAGE` on schema `spock` can call it; by default, only superusers have that
privilege.

### ARGUMENTS

The function accepts the following arguments:

- `subscription_name` - The name of an existing subscription.
- `replication_set` - The name of the replication set to add to the
  subscription.

### EXAMPLE

The following example adds a replication set named audit_only to a
subscription named sub_n2_n1:

```sql
postgres=# SELECT spock.sub_add_repset('sub_n2_n1', 'audit_only');
-[ RECORD 1 ]--+--
sub_add_repset | t
```
