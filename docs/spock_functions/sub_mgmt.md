# Subscription Management Functions

Each node in a multi-master scenario contains one or more subscriptions that
identify the publisher node; the subscriber acts as the replication target for
the publisher.


| Command  | Description
|----------|-------------
| [spock.sub_create](functions/spock_sub_create.md) | Create a subscription.
| [spock.sub_drop](functions/spock_sub_drop.md) | Drop a subscription.
| [spock.sub_disable](functions/spock_sub_disable.md) | Disable a subscription and disconnect it from the provider.
| [spock.sub_enable](functions/spock_sub_enable.md) | Enables a disabled subscription.
| [spock.sub_alter_interface](functions/spock_sub_alter_interface.md) | Switch the subscription to use a different interface to connect to the provider node.
| [spock.sub_alter_sync](functions/spock_sub_alter_sync.md) | Synchronize all unsynchronized tables in a single operation.
| [spock.sub_resync_table](functions/spock_sub_resync_table.md) | Resynchronize a single table.
| [spock.sub_wait_for_sync](functions/spock_sub_wait_for_sync.md) | Wait for a subscription to finish synchronization after a `spock.sub_create` or `spock.sub_alter_sync`.
| [spock.table_wait_for_sync](functions/spock_table_wait_for_sync.md) | Same as `spock.sub_wait_for_sync`, but waits only for the subscription's initial sync and the named table.
| [spock.sub_show_status](functions/spock_sub_show_status.md) | Shows status and basic information about subscription.
| [spock.sub_show_table](functions/spock_sub_show_table.md) | Shows synchronization status of a table.
| [spock.sub_add_repset](functions/spock_sub_add_repset.md) | Adds a replication set to a subscriber.
| [spock.sub_remove_repset](functions/spock_sub_remove_repset.md) | Removes a replication set from a subscriber.

## Creating a Subscription

To create a subscription from the current node to a publisher node with Spock,
connect to the server with psql and invoke the `spock.sub_create` command:

```sql
SELECT spock.sub_create(subscription_name, provider_dsn, replication_sets,
    synchronize_structure, synchronize_data, forward_origins, apply_delay,
    force_text_transfer, enabled, skip_schema)
```

Parameters include:

- `subscription_name` is the unique name of the subscription.
- `provider_dsn` is the connection string to a provider.
- `replication_sets` is an array of replication sets that you wish to
  subscribe to. The sets must already exist; the default is
  `{default,default_insert_only,ddl_sql}`.
- `synchronize_structure` is a boolean value that specifies if Spock should
  synchronize the structure from provider to the subscriber; the default is
  `false`.
- `synchronize_data` specifies if Spock should synchronize data from provider
  to the subscriber; the default is `false`.
- `forward_origins` is an array of origin names to forward. Currently, the
  only supported values are an empty array meaning don't forward any changes
  that didn't originate on provider node (this is useful for two-way
  replication between the nodes), or `{all}` which means replicate all changes
  no matter what is their origin. The default is `{}` (an empty array, meaning only local changes are forwarded).
- `apply_delay` specifies how long to delay replication; the default is `0`
  seconds.
- set `force_text_transfer` to `true` to force the provider to replicate all
  columns using a text representation (which is slower, but may be used to
  change the type of a replicated column on the subscriber); the default is
  `false`.
- `enabled` specifies if the subscription starts when it is created; the
  default is `true`.
- `skip_schema` is an array of schema names to exclude from the initial
  structure and data synchronization; `spock.sub_alter_sync` doesn't apply
  it. The default is `{}`.

For example, the following command:

```sql
SELECT spock.sub_create('accts',
    'host=178.12.15.12 user=carol dbname=accounting', ARRAY['payables']);
```

Creates a subscription named `accts` that connects to the `accounting`
database on `178.12.15.12`, authenticating with the credentials of a user
named `carol`. The `payables` replication set is subscribed to the new
subscription.

## Dropping a Subscription

To drop a subscription with Spock, connect to the server with psql and invoke
the `spock.sub_drop` command:

```sql
SELECT spock.sub_drop(subscription_name, ifexists)
```

Parameters include:

- `subscription_name` is the name of the existing subscription.
- if `ifexists` is `true`, an error is not thrown if the specified
  subscription does not exist; the default is `false`.

For example, the following command:

```sql
SELECT spock.sub_drop('accts', true);
```

Drops a subscription named `accts`; if the subscription does not exist, an
error message will be suppressed by the `true` trailing parameter (`ifexists =
true`).


## Subscription Management Functions

You can use the following settings to control and manage your subscriptions.

### spock.sub_create

Use `spock.sub_create` to create a subscription from current node to the
provider node.

`spock.sub_create(subscription_name name, provider_dsn text,
replication_sets text[], synchronize_structure boolean,
synchronize_data boolean, forward_origins text[], apply_delay interval,
force_text_transfer boolean, enabled boolean, skip_schema text[])`

The command does not wait for completion before returning to the caller.

Parameters:

- `subscription_name` is the unique name of the subscription.
- `provider_dsn` is the connection string to a provider.
- `replication_sets` is an array of existing replication sets to which you
  are subscribing. The default is `{default,default_insert_only,ddl_sql}`.
- `synchronize_structure` tells Spock if it should synchronize the structure
  from the provider to the subscriber; the default is `false`.
- `synchronize_data` tells Spock to synchronize data from provider to the
  subscriber; the default is `false`.
- `forward_origins` is an array of origin names to forward. Currently, the
  only supported values are an empty array meaning don't forward any changes
  that didn't originate on the provider node (this is useful for two-way
  replication between the nodes), or `{all}` which means replicate all
  changes regardless of their origin. The default is `{}` (an empty array, meaning only local changes are forwarded).
- `apply_delay` is an interval that specifies how long to delay
  replication; the default is `0` seconds.
- `force_text_transfer` forces the provider to replicate all columns using
  a text representation (which is slower, but may be used to change the type
  of a replicated column on the subscriber) when set to `true`. The default
  is `false`.
- `enabled` specifies if the subscription starts when it is created; the
  default is `true`.
- `skip_schema` is an array of schema names to exclude from the initial
  structure and data synchronization; `spock.sub_alter_sync` doesn't apply
  it. The default is `{}`.

The `subscription_name` is used as `application_name` by the replication
connection. This means that it's visible in the `pg_stat_replication`
monitoring view.

!!! warning

    A subscription can be listed in `synchronous_standby_names`, but we do
    not recommend it. To protect against losing data when a node fails,
    use physical standbys, and write the rule so that a commit needs the
    confirmation of a physical standby. A rule the subscriber can satisfy
    alone, such as `FIRST 1 (subscriber, standby)`, does not give that.

    When a commit needs the confirmation of the subscriber to satisfy
    the rule, and `synchronous_commit` is `on` or higher:

    - A commit on the provider returns once the subscriber has applied and
      flushed it.
    - It costs far more latency than a physical standby: the whole
      transaction is decoded, sent and applied before the commit returns.
    - Any problem on the subscriber, such as an apply error, a disabled
      subscription or a reconnect, blocks the commits on the provider that
      wait for it.
    - A row that was confirmed can still be overwritten later by conflict
      resolution.

Use `spock.sub_wait_for_sync(subscription_name)` to wait for the
subscription to asynchronously start replicating and complete any needed
schema and/or data sync.

### spock.sub_drop

Use `spock.sub_drop` to disconnect the subscription and remove it from the
catalog.

`spock.sub_drop(subscription_name name, ifexists bool)`

Parameters:

- `subscription_name` is the name of an existing subscription.
- `ifexists` tells the Spock extension how to handle the error if the
  subscription does not exist. If `true`, an error is not thrown if the
  subscription does not exist; the default is `false`.

### spock.sub_disable

Use `spock.sub_disable` to disable a subscription and disconnect it from the
provider.

`spock.sub_disable(subscription_name name, immediate bool)`

Parameters:

- `subscription_name` is the name of an existing subscription.
- `immediate` tells Spock when to stop the subscription. If set to `true`,
  the subscription is stopped immediately, and the function raises an error
  when you call it inside a transaction block; if set to `false` (the
  default), it will be only stopped at the end of current transaction.

### spock.sub_enable

Use `spock.sub_enable` to enable a disabled subscription.

`spock.sub_enable(subscription_name name, immediate bool)`

Parameters:
- `subscription_name` is the name of the existing subscription.
- `immediate`, if set to `true`, makes the function raise an error when you
  call it inside a transaction block; it has no other effect. In either case,
  the subscription starts after the transaction commits. The default is
  `false`.

### spock.sub_alter_interface

Use `spock.sub_alter_interface` to modify the subscription to use a different
interface to connect to provider node.

`spock.sub_alter_interface(subscription_name name, interface_name name)`

Parameters:

- `subscription_name` is the name of an existing subscription.
- `interface_name` is the name of an existing interface of the current
  provider node.

### spock.sub_alter_sync

Use `spock.sub_alter_sync` to synchronize all unsynchronized tables in all
sets in a single operation.

`spock.sub_alter_sync(subscription_name name, truncate bool)`

Tables are copied and synchronized one by one. The command does not wait for
completion before returning to the caller. Use `spock.sub_wait_for_sync` to
wait for completion.

Parameters:

- `subscription_name` is the name of an existing subscription.
- `truncate` tells Spock if it should truncate tables before copying. If
  `true`, tables will be truncated before copy; the default is `false`.

!!! warning

    When `truncate` is `true`, Spock truncates each table with `TRUNCATE ...
    CASCADE`. This also empties every table that references it through a
    foreign key, directly or through a chain of foreign keys, and Spock doesn't
    resynchronize those tables.

### spock.sub_resync_table

Use `spock.sub_resync_table` to resynchronize an existing table.

`spock.sub_resync_table(subscription_name name, relation regclass, truncate boolean DEFAULT true)`

!!! warning

    When `truncate` is `true` (the default), this function truncates the table
    immediately, and only then begins synchronizing it, so the table is empty
    while it's being synchronized. Spock truncates the table with `TRUNCATE ...
    CASCADE`. This also empties every table that references it through a
    foreign key, directly or through a chain of foreign keys, and Spock doesn't
    resynchronize those tables. Check the full chain of referencing tables
    before you resynchronize. Rows that exist only on the subscriber are lost,
    so copy any you need to keep before you resynchronize. With `truncate` set
    to `false`, Spock keeps those rows, so the table can still differ from the
    provider, and the copy fails if the subscriber already has rows with the
    same keys, and Spock still marks the table as synchronized, so check the
    log.

    The command does not wait for completion before returning to the caller.
    To wait for completion, use `spock.table_wait_for_sync`, after the
    transaction that calls `spock.sub_resync_table` commits; the resync
    can't start until then.

Parameters:

- `subscription_name` is the name of an existing subscription.
- `relation` is the name of an existing table, optionally qualified.
- `truncate` tells Spock if it should truncate the table before copying; the
  default is `true`.

### spock.sub_wait_for_sync

Use `spock.sub_wait_for_sync` to wait for a subscription to finish
synchronization after a `spock.sub_create` or `spock.sub_alter_sync`.

`spock.sub_wait_for_sync(subscription_name name)`

This function waits until the subscription's initial schema/data sync, if any,
are done, and until any tables pending individual resynchronisation have also
finished synchronising.

Parameters:

- `subscription_name` is the name of an existing subscription.

For best results, run `SELECT spock.wait_slot_confirm_lsn(NULL, NULL)` on the
provider after any replication set changes that requested resyncs, and only
then call `spock.sub_wait_for_sync` on the subscriber.

### spock.table_wait_for_sync

Use `spock.table_wait_for_sync` to wait only for the subscription's initial
sync and the named table.

`spock.table_wait_for_sync(subscription_name name, relation regclass)`

Same as `spock.sub_wait_for_sync`, but waits only for the subscription's
initial sync and the named table. Other tables pending resynchronisation are
ignored.

### spock.wait_slot_confirm_lsn

Use `spock.wait_slot_confirm_lsn` to wait until all replication slots on the
current node have confirmed a log sequence number (LSN).

`SELECT spock.wait_slot_confirm_lsn(NULL, NULL)`

When both arguments are `NULL`, the function returns when every slot's
`confirmed_flush_lsn` passes the end of the last transaction that the
current session committed or, if the session hasn't committed one, the WAL
insert position at the time of the call. The function has no timeout, and
waits forever if the named slot doesn't exist or the server has no logical
slots; set `statement_timeout` to limit the wait.

Options include:

- optionally may wait for only one replication slot (first argument).
- optionally may wait for an arbitrary log sequence number (LSN) passed
  instead of the insert LSN (second argument); both are usually just left
  `NULL`.

This function is very useful to ensure all subscribers have received changes
up to a certain point on the provider.

### spock.sub_show_status

Use `spock.sub_show_status` to show status and basic information about a
subscription.

`spock.sub_show_status(subscription_name name)`

Parameters:

- `subscription_name` is the optional name of an existing subscription. If
  no name is provided, the function will show the status of all
  subscriptions on the local node.

### spock.sub_show_table

Use `spock.sub_show_table` to show the synchronization status of a table.

`spock.sub_show_table(subscription_name name, relation regclass)`

Parameters:

- `subscription_name` is the name of an existing subscription.
- `relation` is the name of an existing table, optionally qualified.

### spock.sub_add_repset

Use `spock.sub_add_repset` to add one replication set into a subscriber.

`spock.sub_add_repset(subscription_name name, replication_set name)`

Does not synchronize, only activates consumption of events.

Parameters:

- `subscription_name` is the name of an existing subscription.
- `replication_set` is the name of a replication set to add to the
  specified subscription.

### spock.sub_remove_repset

Use `spock.sub_remove_repset` to remove one replication set from a subscriber.

`spock.sub_remove_repset(subscription_name name, replication_set name)`

Parameters:

- `subscription_name` is the name of the existing subscription.
- `replication_set` is the name of replication set to remove.

