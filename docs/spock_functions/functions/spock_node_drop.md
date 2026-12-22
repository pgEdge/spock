## NAME

spock.node_drop()

### SYNOPSIS

```sql
spock.node_drop(node_name name, ifexists boolean)
```

### RETURNS

- true if the node was dropped successfully.

- false if the node did not exist and ifexists was set to true.

- ERROR if the call has invalid parameters, if the invoker has insufficient
  privileges, or the node cannot be removed due to existing dependencies.

### DESCRIPTION

Removes an existing Spock node from the cluster metadata.

This function deletes the node definition and all associated metadata from the
Spock catalogs. It does not remove any PostgreSQL data directory or stop
the PostgreSQL server; it only removes Spock’s logical representation of the
node.

If ifexists is set to false (default), an error is raised when the specified
node does not exist. If ifexists is true, the function returns false
instead of raising an error.

The function raises an error if any subscription still references the node.
When you drop the local node, the function also drops every replication slot of
the current database whose name contains `spk_` and that uses the Spock output
plugin. If Spock cannot drop one of those slots, the function raises an error
that says the slots are still active, even when the cause is a missing
`REPLICATION` attribute; slots it dropped before the error stay dropped. After
an error, check `pg_replication_slots` to see which slots remain.

This command modifies Spock catalog tables. Spock doesn't check for superuser
privileges in this function. Any role with `USAGE` on schema `spock` can call
it; by default, only superusers have that privilege. Dropping the local node
also requires the `REPLICATION` attribute when a matching slot exists.

### ARGUMENTS

The function accepts the following arguments:

- `node_name` - The name of the existing Spock node to remove.
- `ifexists` - If true, do not raise an error when the node does not exist;
  return false instead. Default is false.

### EXAMPLE

The following function call drops a node named 'n3':

```sql
inventory=# SELECT spock.node_drop('n3');
 node_drop
-----------
 t
(1 row)
```
