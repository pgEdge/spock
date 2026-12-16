## NAME

spock.sub_drop()

### SYNOPSIS

spock.sub_drop (subscription_name name, ifexists boolean)

### RETURNS

The function is declared to return `oid`, but it returns a boolean value
in that type: 1 if it dropped the subscription, or 0 if the subscription
does not exist and ifexists is true.

### DESCRIPTION

Disconnects and removes a subscription from the cluster.

This function terminates the replication connection for the specified
subscription and removes all associated metadata from the Spock catalogs. It
does not affect data that has already been replicated to the subscriber.

If ifexists is set to false (default), an error is raised when the specified
subscription does not exist. If ifexists is true, the function returns 0
without error.

Returns NULL if any argument is NULL.

Spock doesn't check for superuser privileges when you run this command;
access is controlled by privileges on schema `spock`. By default, only
superusers and the role that created the extension can use that schema.

### ARGUMENTS

subscription_name

    The name of the existing subscription to remove.

ifexists

    If true, do not raise an error when the subscription does not exist.
    Default is false.

### EXAMPLE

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
