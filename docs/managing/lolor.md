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

After adding a node with Zodan (`spock.add_node()`), check that the lolor
tables are in the `default` set on the new node before applications use
large objects there:

```sql
SELECT nspname, relname, set_name
FROM spock.tables
WHERE nspname = 'lolor';
```

Each table must show `default` in `set_name`. If any table is in no
replication set, add it on the new node with
`spock.repset_add_table()` before applications use large objects there.
Otherwise, large objects created, changed or unlinked on the new node are
not replicated to the other nodes.
