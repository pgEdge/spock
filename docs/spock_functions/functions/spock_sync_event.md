# spock.sync_event

The `spock.sync_event()` function creates a synchronization event in the
replication stream and returns its Log Sequence Number (LSN).

## Synopsis

```sql
spock.sync_event(transactional boolean DEFAULT false)
```

## Returns

The function returns the Log Sequence Number (LSN) of the created
synchronization event as `pg_lsn`.

## Description

The `spock.sync_event()` function creates a synchronization event in the
replication stream and returns its LSN.

This function inserts a special synchronization marker into the logical
replication stream at the current write position. The returned LSN identifies
this marker's location in the provider's write-ahead log. On a subscriber,
pass the LSN to the `spock.wait_for_sync_event()` procedure to wait until the
subscriber has received and applied replication up to this point.

Synchronization events are useful for coordinating activities across multiple
nodes in a replication topology. By creating a sync event on a provider and
then waiting for subscribers to reach that LSN, you can ensure all nodes have
processed a consistent set of changes before proceeding with operations that
depend on synchronized state.

The sync event itself does not contain data or modify any tables; the event
serves purely as a coordination marker in the replication stream.

This function modifies the replication stream by inserting a sync marker.

## Arguments

The function accepts the following argument:

- `transactional` - If `false` (the default), Spock writes the marker
  immediately, outside the calling transaction, so the marker persists even if
  the transaction rolls back. If `true`, Spock writes the marker when the
  calling transaction commits, in order with the transaction's changes.
  `spock.wait_for_sync_event` can still return `true` before that transaction
  commits, because any other transaction that changes data and commits later on
  that provider also moves the subscriber past the marker's LSN. While the
  transaction is open, other calls to `spock.sync_event` on that node wait
  until it commits or rolls back. If the transaction rolls back, Spock discards
  the marker; `spock.wait_for_sync_event` then returns `true` after the
  subscriber applies a later transaction or non-transactional marker from that
  provider, or returns `false` when its timeout expires. This argument was
  added in Spock 5.0.7.

## Example

In the following example, the `spock.sync_event()` function creates a
synchronization event and returns the LSN:

```sql
SELECT spock.sync_event();
-[ RECORD 1 ]---------
sync_event | 0/333F410
```

For more information about using synchronization events with Zero-Downtime Add
Node, see the [ZODAN Tutorial](../../modify/zodan/zodan_tutorial.md).
