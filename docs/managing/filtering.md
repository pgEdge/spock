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

You can use a volatile function inside `row_filter` but use caution with
regard to `writes` as any expression that will do writes could potentially
throw an error and stop replication.

It's worth noting that the `row_filter` is running inside the
replication session, so session specific expressions such as `CURRENT_USER`
will have the values of the replication session and not the session that did
the writes.

A `row_filter` depends on the columns it uses, and on any other table it
refers to. Dropping one of them takes the filtered table out of the
replication set, since the filter can no longer be evaluated, while the
table itself stays. With automatic DDL replication off, such a `DROP`
fails unless it is given `CASCADE`. With it on, the statement is treated as
`CASCADE`. In both cases the removed membership is reported in a NOTICE.
Add the table to the replication set again, with a new `row_filter`, to go
on replicating it.

## Row Filtering on the Subscriber

On the subscriber, row-based filtering can be implemented using the standard
`BEFORE TRIGGER` mechanism. You must mark triggers as either `ENABLE REPLICA`
 or `ENABLE ALWAYS` or they will not be executed by the replication
process.
