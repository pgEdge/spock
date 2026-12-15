# Filtering

Spock allows row based filtering on both the provider side and the
subscriber side.

## Row Filtering on the Provider

On the provider, you can implement row filtering with the `row_filter`
property of the `spock.repset_add_table` function. The `row_filter` is a
normal PostgreSQL expression with the same limitations as the `CHECK`
constraint.

A simple `row_filter` would look something like `row_filter := 'id > 0'`;
this filter ensures that only rows where values of `id` column is greater
than zero are replicated.

On PostgreSQL 17 and earlier, you can use a volatile function inside
`row_filter`, but use caution with regard to writes; any expression that
writes could throw an error and stop replication.

On PostgreSQL 18 and later, Spock checks each `row_filter` with the rules
that PostgreSQL applies to publication row filters. On those versions,
`spock.repset_add_table` rejects a filter that uses a volatile or stable
function, or a user-defined function, operator, type, or collation.

It's worth noting that the `row_filter` is running inside the
replication session, so session specific expressions such as `CURRENT_USER`
will have the values of the replication session and not the session that did
the writes.

## Row Filtering on the Subscriber

On the subscriber, row-based filtering can be implemented using the standard
`BEFORE TRIGGER` mechanism. You must mark triggers as either `ENABLE REPLICA`
 or `ENABLE ALWAYS` or they will not be executed by the replication
process.
