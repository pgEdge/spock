## NAME

spock.sub_alter_interface()

### SYNOPSIS

```sql
spock.sub_alter_interface (subscription_name name, interface_name name)
```

### RETURNS

- true if the interface was successfully changed.

- false if the subscription already uses the interface; the function
  changes nothing.

- Raises an ERROR if the subscription or interface does not exist, or
  if the call has invalid parameters or insufficient privileges.

### DESCRIPTION

Changes the network interface used by a subscription to connect to its
provider node.

This function modifies an existing subscription to use a different interface
when establishing the replication connection to the provider. The specified
interface must already exist on the provider node.

This is useful for switching between different network paths, such as moving
from a public network to a private network connection, or switching to a
different hostname or IP address for the same provider node.

The subscription connection will be restarted using the new interface.

This function writes metadata into the Spock catalogs.

Spock doesn't check for superuser privileges in this function. Any role with
`USAGE` on schema `spock` can call it; by default, only superusers have that
privilege.

### ARGUMENTS

The function accepts the following arguments:

- `subscription_name` - The name of an existing subscription.
- `interface_name` - The name of an existing interface on the provider node.

### EXAMPLE

The following example modifies the interface used when connecting to the
replication cluster to use the connection string associated with an
interface named private_net:

```sql
postgres=# SELECT spock.sub_alter_interface('sub_n2_n1', 'private_net');
 sub_alter_interface
---------------------
 t
(1 row)
```
