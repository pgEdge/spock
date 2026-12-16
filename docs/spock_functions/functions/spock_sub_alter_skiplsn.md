## NAME

`spock.sub_alter_skiplsn()`

### SYNOPSIS

`spock.sub_alter_skiplsn (subscription_name name, lsn pg_lsn) RETURNS boolean`

### RETURNS

`true`. The function raises an error if the subscription does not exist.

### DESCRIPTION

Skips the one remote transaction whose commit LSN matches `lsn`. Use this
function to get past a transaction that the subscription cannot apply.

When the subscription receives the transaction that commits at that LSN, Spock
skips all of its changes, logs that it skipped the transaction, and clears the
setting. If the next transaction that Spock applies changes data and commits at
a different LSN, Spock clears the setting and applies the transaction, so use
the exact commit LSN of the transaction to skip. Spock logs a `skip-LSN ...
cleared` warning in both cases; after a successful skip, the warning's detail
line can still report that the LSN didn't match.

Spock does not replay or repair the skipped changes on this node.

Spock doesn't check for superuser privileges when you run this command;
access is controlled by privileges on schema `spock`. By default, only
superusers and the role that created the extension can use that schema.

### ARGUMENTS
    subscription_name
        The name of an existing subscription.
    lsn
        The commit LSN of the remote transaction to skip.

### EXAMPLE

    postgres=# SELECT spock.sub_alter_skiplsn('sub_n1_to_n2', '0/16B6A50');
     sub_alter_skiplsn
    -------------------
     t
    (1 row)
