## NAME

`spock.sub_alter_skiplsn()`

### SYNOPSIS

```sql
`spock.sub_alter_skiplsn (subscription_name name, lsn pg_lsn) RETURNS boolean`
```

### RETURNS

`true`. The function raises an error if the subscription does not exist.

### DESCRIPTION

Skips the one remote transaction whose commit LSN matches `lsn`. Use this
function to get past a transaction that the subscription cannot apply.

When the subscription receives the transaction that commits at that LSN,
Spock skips all of its changes, logs that it skipped the transaction, and
clears the setting. If the next transaction that Spock applies commits at a
different LSN, Spock clears the setting and logs a warning instead, so use
the exact commit LSN of the transaction to skip.

To find the commit LSN of a transaction that failed, query the
`commit_lsn` column of `spock.get_pending_exceptions()`.

Spock does not replay or repair the skipped changes on this node.

Spock doesn't check for superuser privileges in this function. Any role with
`USAGE` on schema `spock` can call it; by default, only superusers have that
privilege.

### ARGUMENTS
```sql
subscription_name
    The name of an existing subscription.
lsn
    The commit LSN of the remote transaction to skip.
```

### EXAMPLE

`SELECT spock.sub_alter_skiplsn('sub_n1_to_n2', '0/16B6A50');`
