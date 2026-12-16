## NAME

`spock.sync_event()`

### SYNOPSIS

```sql
spock.sync_event(transactional boolean DEFAULT false)
```

### RETURNS

The function returns the Log Sequence Number (LSN) of the created
synchronization event as `pg_lsn`.

### DESCRIPTION

The `spock.sync_event()` function creates a synchronization event in the
replication stream and returns its LSN.

This function inserts a special synchronization marker into the logical
replication stream at the current write position. The returned LSN identifies
this marker's location in the write-ahead log and can be used with the
`spock.wait_for_sync_event()` procedure on a subscriber to verify that the
subscriber has received and applied replication up to this point. See
[Using spock.sync_event to Confirm Synchronization](../../monitoring/spock_sync_event.md).

Synchronization events are useful for coordinating activities across multiple
nodes in a replication topology. By creating a sync event on a provider and
then waiting for subscribers to reach that LSN, you can ensure all nodes have
processed a consistent set of changes before proceeding with operations that
depend on synchronized state.

The sync event itself does not contain data or modify any tables; the event
serves purely as a coordination marker in the replication stream.

This function modifies the replication stream by inserting a sync marker.

### ARGUMENTS

- `transactional` (optional, default `false`) - When `false`, the sync event
  marker is emitted immediately into the WAL stream, independent of the calling
  transaction. When `true`, the marker is bound to the calling transaction and
  is only visible to subscribers if the transaction commits. With `true`,
  `spock.wait_for_sync_event()` can return `true` before the marked transaction
  commits, because any other transaction that changes data and commits later on
  that provider also moves the subscriber past the marker's LSN. While the
  transaction is open, other calls to `spock.sync_event()` on that node wait
  until it commits or rolls back. If the transaction rolls back,
  `spock.wait_for_sync_event()` still returns `true` for that LSN once the
  subscriber applies a later transaction or non-transactional marker from the
  provider; until then it returns `false` when its timeout expires.

### EXAMPLE

In the following example, the `spock.sync_event()` function creates a
synchronization event and returns the LSN:

```sql
postgres=# SELECT spock.sync_event();
-[ RECORD 1 ]---------
sync_event | 0/26E63C0
```

For more information about using synchronization events with Zero-Downtime Add
Node, see the [ZODAN Tutorial](../../modify/zodan/zodan_tutorial.md).
