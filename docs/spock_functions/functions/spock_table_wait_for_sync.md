## NAME

spock.table_wait_for_sync()

### SYNOPSIS

```sql
spock.table_wait_for_sync (subscription_name name, relation regclass)
```

### RETURNS

void (returns nothing upon successful completion).

### DESCRIPTION

Waits until the specified table has completed synchronization for the given
subscription.

This function blocks the current session until the specified table finishes
its synchronization process. This is useful when you need to ensure a
specific table is fully synchronized before proceeding with operations that
depend on its data.

Unlike spock.sub_wait_for_sync() which waits for all tables in a
subscription to sync, this function targets a single table. This allows for
more granular control when monitoring synchronization progress or when only
specific tables are critical to downstream operations.

For optimal results, execute spock.wait_slot_confirm_lsn() on the provider
node after making replication set changes that trigger table resyncs. This
ensures the provider has flushed all necessary changes before checking sync
status on the subscriber. Only after the provider confirms the LSN should
you call spock.table_wait_for_sync() on the subscriber.

The function will continue waiting indefinitely until the table
synchronization completes, so callers should ensure the subscription is
actively processing and that there are no blocking issues preventing sync
completion.

The function raises an error if it runs in a transaction that uses the
REPEATABLE READ or SERIALIZABLE isolation level, if the subscription is
dropped while the function waits, or if the synchronization of the table
fails while the table is set to stop on error. It also raises an error if
the subscription has no synchronization status for the table, for example
because the table was added to a replication set after the subscription
was created and hasn't been synchronized.

### ARGUMENTS

The function accepts the following arguments:

- `subscription_name` - The name of the subscription to monitor.
- `relation` - The name of the table to wait for, specified as a regclass (can
  be schema-qualified).

### EXAMPLE

```sql
postgres=# SELECT spock.table_wait_for_sync('sub_n2_n1', 'public.mytable');
 table_wait_for_sync
---------------------

(1 row)
```
