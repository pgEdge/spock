# Adding a Node with pgBackRest

You can use a pgBackRest backup to populate a new cluster node, and then
add that node to your cluster with the Spock extension. In the following
high-level walkthrough, we walk through the steps you can use to add a
fourth node (`n4`) to a three-node cluster (`n1`, `n2`, and `n3`).

1. Create a 
   [pgBackRest stanza](https://pgbackrest.org/user-guide.html#quickstart/create-stanza).
   This step is required as the stanza defines the cluster configuration,
   which is essential for backup and restore operations.

2. Perform a full backup of your primary node, `n1`. The backup can be
   stored in an S3 bucket, a network-shared folder, or a local directory
   (if all nodes are on the same machine).

3. [Restore the backup](https://pgbackrest.org/user-guide.html#restore)
   from `n1` to the data directory of `n4`. This prepares `n4` to
   become a replica of `n1`.

4. Configure streaming replication on `n4`, making the node a replica of
   `n1`. This ensures that `n4` contains all transactions on `n1` since
   the backup was taken, ensuring `n4` is 100 percent synchronized with
   `n1`.

5. Check `n1`, `n2`, and `n3` for database and role settings of
   `spock.readonly`; such a setting overrides the `ALTER SYSTEM` value, so a
   role or database set to `off` can still write. Run the following query on
   each node; it returns no rows when there are none:

    ```sql
    SELECT d.datname, r.rolname, s.setconfig
      FROM pg_db_role_setting AS s
      LEFT JOIN pg_database AS d ON d.oid = s.setdatabase
      LEFT JOIN pg_roles AS r ON r.oid = s.setrole
     WHERE s.setconfig::text LIKE '%spock.readonly=%';
    ```

    Remove each setting with `ALTER DATABASE <name> RESET spock.readonly` or
    `ALTER ROLE <name> RESET spock.readonly` (add `IN DATABASE <name>` when
    both columns are set) before you set read-only mode; `user` mode rejects
    these commands. A session keeps the value it connected with, so reconnect
    the clients that use those roles or databases.

    Then set nodes `n1`, `n2`, and `n3` to read-only mode with `ALTER SYSTEM
    SET spock.readonly = 'user'`, and reload the configuration on each node.
    This step is crucial because `n4` has configurations copied from `n1` that
    are not valid for `n4`. In `user` mode, the nodes reject local writes but
    keep applying replicated rows, so `n1` still receives the changes that `n2`
    and `n3` committed before they became read-only. Don't run DDL until you
    turn read-only mode off; `user` mode rejects replicated DDL. A transaction
    that wrote before you set read-only mode can still commit, so on each node,
    wait until the in-flight write transactions finish. Run the following query
    as a superuser or a member of `pg_read_all_stats`, because other roles
    can't see other users' transactions; it returns no rows when they have
    finished:

    ```sql
    SELECT pid, xact_start FROM pg_stat_activity
     WHERE backend_type = 'client backend' AND backend_xid IS NOT NULL;
    ```

    A session that is in the middle of one long-running statement keeps writing
    until that statement ends, and the query above doesn't list it; stop those
    clients, or have them reconnect, before you continue.

    That query doesn't list prepared transactions, and a prepared transaction
    can still commit after you set read-only mode. Commit or roll back each
    one until the following query returns no rows on each node:

    ```sql
    SELECT gid, owner, database FROM pg_prepared_xacts;
    ```

    To confirm that `n1` has applied the changes from `n2` and `n3`, run
    `SELECT spock.sync_event();` on `n2` and on `n3`, and note the LSN that
    each call returns. Then, as a superuser on `n1`, turn read-only mode
    off for your session and wait for each LSN in that session; the `CALL`
    statement is rejected while the session is read-only:

    ```sql
    SET spock.readonly = off;
    CALL spock.wait_for_sync_event(NULL, 'n2', '<lsn_from_n2>', 600);
    CALL spock.wait_for_sync_event(NULL, 'n3', '<lsn_from_n3>', 600);
    ```

    Each call returns `t` when `n1` has applied the changes up to that LSN.
    If a call returns `f`, the timeout expired; don't continue until the
    call returns `t`.

    If `n1` has Spock in more than one database, do this step in every
    database before you go on to step 6.

6. Terminate all ongoing transactions on `n1`, `n2`, and `n3`. This
   prevents any long-running queries from interfering during the
   configuration changes.

7. Edit the `shared_preload_libraries` parameter on `n4`, removing
   `spock`. This prevents Spock from using the old configuration from
   `n1` on `n4`. Also change the `archive_command` parameter on `n4`; the
   restored command names `n1`'s stanza, so after you promote `n4`, it
   would archive `n4`'s WAL into `n1`'s backup repository. Set the
   `--stanza` option in the command to a new stanza for `n4`, and create
   that stanza after you promote `n4`.

8. Don't allow clients to connect to n4 until step 15. Before you start `n4`,
   configure its `pg_hba.conf` to reject application roles but keep allowing
   the Spock connections from `n1`, `n2`, and `n3`, including replication
   connections, and from `n4` itself to its own DSN; step 14 needs them. Then
   start `n4`, allowing the node to become a replica of `n1`. This step
   ensures that `n4` contains all transactions from `n1`. Before you promote
   `n4`, wait until `pg_last_wal_replay_lsn()` on `n4` reaches the
   `pg_current_wal_lsn()` value on `n1`.

9. Promote `n4` to the role of primary node or configure the node as a
    standalone node with Spock disabled. This step finalizes `n4` as the new
    primary node in your replication setup.

10. Remove the Spock configuration that `n4` copied from `n1`. While `spock` is
    out of `shared_preload_libraries`, Spock functions such as
    `spock.node_drop()` fail with the error `spock is not in
    shared_preload_libraries`, so drop the extension instead, and then drop the
    copied replication slots and Spock's replication origins. Spock names each
    origin after its subscription's slot, so both names begin with `spk_`; the
    query keeps origins that other tools created. Dropping the extension
    removes only Spock's catalog; your tables and data stay. If `DROP
    EXTENSION` reports objects that depend on Spock, such as a view on a Spock
    table, drop them first and recreate them after step 13; `CASCADE` would
    drop them without notice. If `n1` has Spock in more than one database, run
    `DROP EXTENSION spock;` on `n4` in each database before you drop the
    origins, and do steps 13 and 14 in each database; remove read-only mode in
    step 15 only after every subscription in every database shows
    `replicating`. Run the following commands on `n4`:

    ```sql
    DROP EXTENSION IF EXISTS spock;
    SELECT pg_drop_replication_slot(slot_name)
      FROM pg_replication_slots WHERE slot_name LIKE 'spk\_%';
    SELECT pg_replication_origin_drop(roname)
      FROM pg_replication_origin WHERE roname LIKE 'spk\_%';
    ```

11. Re-add `spock` to the `shared_preload_libraries` parameter on `n4`.
    This prepares `n4` to handle replication in the new role.

12. Restart `n4` to apply the changes made in the previous steps.

13. Create the Spock extension on `n4` with `CREATE EXTENSION spock;`, and then
    create node `n4` with `spock.node_create()`, so `n4` can join the
    replication cluster with `n1`, `n2`, and `n3`. Dropping the extension in
    step 10 also removed your tables from their replication sets, so add them
    again before any write on `n4`; for example, run `SELECT
    spock.repset_add_all_tables('default', ARRAY['public']);`. That example
    adds every table to `default` without a row filter; if tables were in other
    replication sets or had row filters, add each one back with
    `spock.repset_add_table()` and its original set and filter instead. You can
    read each table's set and filter on `n1` from
    `spock.replication_set_table`; create any custom replication sets on `n4`
    with `spock.repset_create()` before you add tables to them. Restore the
    rest of `n1`'s replication configuration the same way: each set's insert,
    update, delete, and truncate settings (`spock.repset_alter()`), each
    table's column list, and each sequence's set (`spock.repset_add_seq()`).

14. Add the following subscriptions between the new node (`n4`) and Nodes 1, 2,
    and 3 (`n1`, `n2`, `n3`) while `n1`, `n2`, and `n3` are still in read-only
    mode. Each name gives the node that owns the subscription first and its
    provider second; for example, create `subn1n4` on `n1`, with `n4` as the
    provider:

    - The `subn1n4` subscription syncs n1 with n4.
    - The `subn2n4` subscription syncs n2 with n4.
    - The `subn3n4` subscription syncs n3 with n4.
    - The `subn4n1` subscription syncs n4 with n1.
    - The `subn4n2` subscription syncs n4 with n2.
    - The `subn4n3` subscription syncs n4 with n3.

15. Wait until all six subscriptions show `replicating` in
    `spock.sub_show_status()` on the nodes that own them; Spock creates each
    subscription's replication slot after `spock.sub_create()` returns, and a
    transaction committed on `n1`, `n2`, or `n3` before that slot exists never
    reaches `n4`. Then remove read-only mode from `n1`, `n2`, and `n3`,
    allowing them to resume normal operations, and allow writes on `n4`. To let
    clients connect to `n4`, remove the application-role restriction from its
    `pg_hba.conf`, keeping the Spock connection rules, and then reload the
    configuration with `SELECT pg_reload_conf();`. You can now restore any
    database or role settings that you removed in step 5.

16. Verify that all nodes (`n1`, `n2`, `n3`, and `n4`) are properly
    configured and synchronized within the cluster. Ensure that
    replication is functioning as expected by checking the status of all
    nodes.

