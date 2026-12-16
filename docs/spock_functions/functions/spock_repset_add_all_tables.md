## NAME

spock.repset_add_all_tables()

### SYNOPSIS

```sql
spock.repset_add_all_tables (set_name name, schema_names text[],
synchronize_data boolean)
```

### RETURNS

- true when the call completes. The function skips unlogged and
   temporary tables and system relations in the named schemas, so `true`
   doesn't mean that every table was added.

- ERROR if the call has invalid parameters, insufficient privileges, or
  the operation fails.

### DESCRIPTION

Adds all existing tables from the specified schemas to a replication set.

This function registers all table objects found in the given schemas with the
specified replication set. Only tables that exist at the time of execution
are added; tables created afterward must be added separately using
spock.repset_add_table().

A table that cannot be replicated is skipped and reported with a WARNING naming
its schema and table; the remaining tables are still added. A table is skipped
when the replication set replicates UPDATEs or DELETEs and the table has no
index-based replica identity, or when the table belongs to an extension listed
in spock.reserved_object. A schema listed in spock.reserved_object is reported
once and passed over as a whole.

A replication set that replicates UPDATEs or DELETEs has to locate the affected
row on the subscriber, so it can only take tables with an index-based replica
identity — a PRIMARY KEY, or a unique index on NOT NULL columns nominated with
ALTER TABLE ... REPLICA IDENTITY USING INDEX. Note that REPLICA IDENTITY FULL
and REPLICA IDENTITY NOTHING do not qualify, even when the table has a PRIMARY
KEY. Tables without an index-based replica identity can be added to a set that
replicates only INSERTs and TRUNCATEs.

Unlike spock.repset_add_table(), which raises an error when the table cannot be
replicated, this function never refuses the whole call on account of a single
relation. A schema that does not exist is still an error.

Views, materialized views, sequences, and UNLOGGED and TEMPORARY tables are not
considered at all.

Partitioned tables and their partitions are collected independently, each in its
own right, and each is checked separately. ALTER TABLE ... REPLICA IDENTITY does
not cascade to partitions in any supported PostgreSQL version, so a partitioned
table and its partitions can differ here: a partition may be skipped while its
parent is added, or the reverse. Spock resolves replication set membership per
relation, so a skipped partition means changes to the rows stored in that
partition are not replicated, even when the parent is a member.

The synchronize_data parameter controls whether existing table data is
immediately synchronized to subscribers. When set to true, Spock queues a copy
of each table that the call adds, other than partitions, for the subscribers
of the set; tables already in the set aren't copied again.

This function writes metadata into the Spock catalogs to track which tables
are part of the replication set.

Spock doesn't check for superuser privileges in this function. Any role with
`USAGE` on schema `spock` can call it; by default, only superusers have that
privilege. The caller also needs `USAGE` on each schema in `schema_names`.

### ARGUMENTS

The function accepts the following arguments:

- `set_name` - The name of an existing replication set.
- `schema_names` - An array of schema names from which all tables will be
  added.
- `synchronize_data` - If true, synchronize existing table data to all
  subscribers immediately. Default is false.

### EXAMPLE

Specify the names of one or more schemas in an array to add all of the
tables in the schemas to the specified replication set; the following
command adds all of the tables in the public schema to the default
replication set:

```sql
postgres=# SELECT spock.repset_add_all_tables('default', ARRAY['public']);
-[ RECORD 1 ]---------+--
repset_add_all_tables | t
```
