## NAME

spock.sub_add_repset()

### SYNOPSIS

spock.sub_add_repset (subscription_name name, replication_set name)

### RETURNS

  - true if the replication set was successfully added.

  - false if the subscription already includes the replication set.

  - ERROR if the subscription does not exist. The function doesn't check
    that the replication set exists.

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

Spock doesn't check for superuser privileges when you run this command;
access is controlled by privileges on schema `spock`. By default, only
superusers and the role that created the extension can use that schema.

### ARGUMENTS

subscription_name

    The name of an existing subscription.

replication_set

    The name of the replication set to add to the subscription.

### EXAMPLE

The following example adds a replication set named audit_only to a 
subscription named sub_n2n1:

    postgres=# SELECT spock.sub_add_repset('sub_n2n1', 'audit_only');
    -[ RECORD 1 ]--+--
    sub_add_repset | t
