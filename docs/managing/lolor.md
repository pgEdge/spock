# Using LOLOR to Manage Large objects

PostgreSQL's logical decoding facility does not support decoding changes to
[large objects](https://www.postgresql.org/docs/current/largeobjects.html);
we recommend instead using the
[LOLOR extension](https://github.com/pgEdge/lolor) to manage large objects.

LOLOR stores large object data in regular tables, which Spock replicates.
`CREATE EXTENSION lolor` is not replicated, so install the extension on
each node, then add its tables to the `default` replication set on every
node:

```sql
SELECT spock.repset_add_table('default', 'lolor.pg_largeobject');
SELECT spock.repset_add_table('default', 'lolor.pg_largeobject_metadata');

-- With lolor 2.0 and later, also add:
SELECT spock.repset_add_table('default', 'lolor.pg_largeobject_description');
```

`spock.repset_add_table()` does not copy existing table data unless
`synchronize_data` is `true`, and it defaults to `false`. Adding a lolor
table to `default` therefore replicates only future changes: if one node
already contains large objects and another node's lolor tables are empty,
the existing large objects remain absent on the second node.

Before relying on replication, either start from an already-consistent
state (for example, add the lolor tables to `default` on every node before
creating any large objects), or synchronize the existing data once when the
destination lolor tables are empty:

```sql
SELECT spock.repset_add_table('default', 'lolor.pg_largeobject',
    synchronize_data := true);
SELECT spock.repset_add_table('default', 'lolor.pg_largeobject_metadata',
    synchronize_data := true);

-- With lolor 2.0 and later, also add:
SELECT spock.repset_add_table('default', 'lolor.pg_largeobject_description',
    synchronize_data := true);
```

Do not enable `synchronize_data` blindly when destination lolor tables
already contain rows; reconcile the data or restore a consistent state
first. The Zodan `spock.add_node()` path synchronizes data separately.

After adding a node with Zodan (`spock.add_node()`), check that the lolor
tables are in the `default` set on the new node before applications use
large objects there:

```sql
SELECT nspname, relname, set_name
FROM spock.tables
WHERE nspname = 'lolor';
```

Each table must show `default` in `set_name`. If any table is missing from
`default`, whether it is in no replication set or only in another set,
add it to `default` on the new node with `spock.repset_add_table()` before
applications use large objects there.
Otherwise, large objects created, changed or unlinked on the new node are
not replicated to the other nodes.
