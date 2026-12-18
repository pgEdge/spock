## NAME

`spock.sub_alter_skiplsn()`

### SYNOPSIS

```sql
spock.sub_alter_skiplsn (subscription_name name, lsn pg_lsn) RETURNS boolean
```

### RETURNS

`true`. The function raises an error if the subscription does not exist.

### DESCRIPTION

Skips the one remote transaction whose commit LSN matches `lsn`. Use this
function to get past a transaction that the subscription cannot apply.

When the subscription receives the transaction that commits at that LSN,
Spock skips all of its changes, logs that it skipped the transaction, and
clears the setting. If the next transaction that changes data on this node
commits at a different LSN, Spock applies it and clears the setting without
skipping anything, so use the exact commit LSN of the transaction to skip. In
both cases, Spock logs a `skip-LSN of subscription ... cleared` warning; its
detail line says whether the transaction's LSN matched the setting.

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

```sql
postgres=# SELECT spock.sub_alter_skiplsn('sub_n1_to_n2', '0/16B6A50');
 sub_alter_skiplsn
-------------------
 t
(1 row)
```
