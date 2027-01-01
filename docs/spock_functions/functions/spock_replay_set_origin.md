## NAME

spock.replay_set_origin()

### SYNOPSIS

spock.replay_set_origin ( origin oid ) RETURNS oid

### RETURNS

The session replication origin that was attached before the call.

### DESCRIPTION

Attaches the session replication origin used by `spock.replay_exception()`:
the rows replayed by that function are stamped with the origin of the node
the logged change came from, so they are not decoded and echoed back to
that node, and `pg_xact_commit_timestamp_origin()` attributes the replayed
commit to the remote change.

The origin is attached with `replorigin_session_setup()`, which fails
cleanly when the origin does not exist or is already in use by another
session.  A transaction callback restores the previous session origin when
the transaction ends, whichever way it ends -- so a replay that is cancelled
or times out cannot leave a foreign origin attached to the session.

Passing `0` restores the previous origin immediately.  A session whose
origin was attached outside this function (an apply or sync worker owns its
session origin for its whole lifetime) is refused.

This is a superuser-only function.

### ARGUMENTS

origin

    The replication origin OID to attach, or `0` to restore the previous
    session origin.

### EXAMPLE

    BEGIN;
    SELECT spock.replay_set_origin(16387);
    INSERT INTO payments SELECT * FROM staged_payments;
    COMMIT;
