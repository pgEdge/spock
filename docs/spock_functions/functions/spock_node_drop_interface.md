## NAME

spock.node_drop_interface()

### SYNOPSIS

spock.node_drop_interface (node_name name, interface_name name)

### RETURNS

  - true if the interface was dropped successfully.

  - ERROR if the node or interface does not exist, if a subscription uses
    the interface, or if the call has invalid parameters.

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

Spock doesn't check for superuser privileges when you run this command;
access is controlled by privileges on schema `spock`. By default, only
superusers and the role that created the extension can use that schema.

### ARGUMENTS

node_name

    The name of an existing Spock node.

interface_name

    The name of the interface to remove from the node.

### EXAMPLE

The following example drops an interface named 'private_net':

    inventory=# SELECT spock.node_drop_interface('n3', 'private_net');
     node_drop_interface
    ---------------------
     t
    (1 row)
