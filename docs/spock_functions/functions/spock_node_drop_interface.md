## NAME

spock.node_drop_interface()

### SYNOPSIS

```sql
spock.node_drop_interface (node_name name, interface_name name)
```

### RETURNS

- true if the interface was dropped successfully.

- Raises an ERROR if the interface does not exist, the call has
  invalid parameters or insufficient privileges, or the interface
  cannot be removed.

### DESCRIPTION

Removes an existing network interface definition from a Spock node.

This function deletes the interface definition from the Spock catalogs. It
does not modify PostgreSQL server configuration or networking settings; it
only removes Spock's logical representation of the interface.

Other nodes that were using this interface to connect will no longer be able
to use it. To avoid a client error, ensure that no active subscriptions rely
on this interface before attempting to remove it.

This function writes metadata into the Spock catalogs but does not modify
PostgreSQL server configuration or networking settings.

Spock doesn't check for superuser privileges in this function. Any role with
`USAGE` on schema `spock` can call it; by default, only superusers have that
privilege.

### ARGUMENTS

The function accepts the following arguments:

- `node_name` - The name of an existing Spock node.
- `interface_name` - The name of the interface to remove from the node.

### EXAMPLE

The following example drops an interface named 'private_net':

```sql
inventory=# SELECT spock.node_drop_interface('n3', 'private_net');
 node_drop_interface
---------------------
 t
(1 row)
```
