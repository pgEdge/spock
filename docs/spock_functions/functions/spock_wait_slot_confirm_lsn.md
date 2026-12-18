## NAME

spock.wait_slot_confirm_lsn()

### SYNOPSIS

spock.wait_slot_confirm_lsn (slotname name, target pg_lsn)

### RETURNS

void (returns nothing upon successful completion).

### DESCRIPTION

Waits until the specified replication slot has confirmed receipt of changes
up to the target Log Sequence Number (LSN).

This function blocks the current session until the replication slot's
confirmed flush LSN reaches or exceeds the specified target LSN. This is
useful for ensuring that a subscriber has received and acknowledged
replication changes before proceeding with subsequent operations.

The confirmed flush LSN represents the position up to which the subscriber
has successfully received, applied, and durably stored the replicated
changes. This function provides a synchronization mechanism to coordinate
activities between the provider and subscriber nodes.

The function doesn't check that the replication slot exists; if the slot
doesn't exist, the function waits forever. The function has no timeout and
continues waiting until the target LSN is reached, so callers should ensure
the target LSN is reachable and that the subscription is actively processing
changes. To limit the wait, set `statement_timeout`.

This function does not modify any data but may block for an extended period
depending on replication lag and network conditions.

### ARGUMENTS

slotname

    The name of the replication slot to monitor. If slotname is NULL, the
    function waits for every logical replication slot on the server and ignores
    physical slots and slots that haven't confirmed a position yet; if the
    server has no logical slots, the function waits forever.

target

    The target Log Sequence Number to wait for. The function returns
    when the slot's confirmed flush LSN reaches or exceeds this
    value. If target is NULL, the function uses the end of the last
    transaction that the current session committed or, if the session
    hasn't committed one, the current WAL insert position.

### EXAMPLE

The following command waits for a slot named spock_local_sync_346_79a to
confirm that it has received changes to the target LSN (0/3000000):

    postgres=# SELECT spock.wait_slot_confirm_lsn('spock_local_sync_346_79a',
    '0/3000000');
     wait_slot_confirm_lsn
    -----------------------

    (1 row)
