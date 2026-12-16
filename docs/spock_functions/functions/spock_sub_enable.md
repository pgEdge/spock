## NAME

`spock.sub_enable()`

### SYNOPSIS

```sql
spock.sub_enable(subscription_name name, immediate boolean)
```

### DESCRIPTION

The `spock.sub_enable()` function enables a subscription. Replication workers
then resume normal processing for that subscription.

This fails if another subscription on this node already has origin
forwarding active; see
[Origin Forwarding](../sub_mgmt.md#origin-forwarding).

A subscription created with `enabled := false` takes no structure or data
synchronization and has no replication slot on the provider. The add-node
procedure creates that slot before it enables the subscription. When such a
subscription is disabled and its replication origin has never moved,
`spock.sub_enable()` checks that the provider has the slot: a logical slot
of plugin `spock_output` in the database the subscription connects to. If
the slot is missing or does not match, the function fails, leaves the
subscription disabled, and gives the command that creates the slot. Run it
in that database on the provider:

```sql
SELECT pg_create_logical_replication_slot('<slot name>', 'spock_output');
```

On PostgreSQL 17 and later, add `failover => true`. Create the slot on the
provider, and then call `spock.sub_enable()` again. Changes made on the
provider before the slot is created are not replicated. If this node is
being added to a cluster, let the add-node procedure create the slot
instead. Because of this check, enabling such a subscription also fails if
the provider cannot be reached.

### ARGUMENTS

The function accepts the following arguments:

- `subscription_name` - The name of an existing subscription.
- `immediate` - If `true`, the function raises an error when it is called
  inside a transaction block; it doesn't start the subscription any sooner.
  In either case, the subscription starts after the current transaction
  commits. The default is `false`.

### EXAMPLE

In the following example, the `spock.sub_enable()` function enables a
subscription named `sub_n1_n2`:

```sql
postgres=# SELECT spock.sub_enable('sub_n1_n2');
 sub_enable
------------
 t
(1 row)
```
