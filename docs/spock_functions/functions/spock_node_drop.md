## NAME

spock.node_drop()

### SYNOPSIS

spock.node_drop(node_name name, ifexists boolean)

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

This command modifies Spock catalog tables. Spock doesn't check for superuser
privileges when you run this command; access is controlled by privileges on
schema `spock`. By default, only superusers and the role that created the
extension can use that schema. When you drop the local node, Spock also drops
the node's replication slots, which requires the `REPLICATION` attribute; if
that fails, Spock reports that the slots are still active, and slots it dropped
before the error stay dropped. After an error, check `pg_replication_slots` to
see which slots remain.

### ARGUMENTS

node_name

    The name of the existing Spock node to remove.

ifexists

    If true, do not raise an error when the node does not exist; return
    false instead. Default is false.

### EXAMPLE

The following function call drops a node named 'n3':

    inventory=# SELECT spock.node_drop('n3');
     node_drop
    -----------
     t
    (1 row)
