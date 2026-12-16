## NAME

spock.repset_add_all_seqs()

### SYNOPSIS

```sql
spock.repset_add_all_seqs (set_name name, schema_names text[],
synchronize_data boolean)
```

### RETURNS

- true when the call completes. The function skips unlogged and
   temporary sequences and system relations in the named schemas, so `true`
   doesn't mean that every sequence was added.

- ERROR if the call has invalid parameters, insufficient privileges, or
  the operation fails.

### DESCRIPTION

Adds all existing sequences from the specified schemas to a replication set.

This function registers all sequence objects found in the given schemas with
the specified replication set. Only sequences that exist at the time of
execution are added; sequences created afterward must be added separately
using spock.repset_add_seq().

The synchronize_data parameter controls whether sequence values are
immediately synchronized across nodes. When set to true, Spock sends the
current value of each sequence that the call adds; sequences already in the
set are skipped.

This function writes metadata into the Spock catalogs to track which
sequences are part of the replication set.

Spock doesn't check for superuser privileges in this function. Any role with
`USAGE` on schema `spock` can call it; by default, only superusers have that
privilege. The caller also needs `USAGE` on each schema in `schema_names`.

**Warning:** If you're deploying a multi-master replication scenario, we
recommend that you not add sequences to a replication set. Instead, use
[Snowflake Sequences](https://github.com/pgEdge/snowflake) to manage
sequences in a distributed environment and avoid conflicts.

### ARGUMENTS

The function accepts the following arguments:

- `set_name` - The name of an existing replication set.
- `schema_names` - An array of schema names from which all sequences will be
  added.
- `synchronize_data` - If true, synchronize the current value of each sequence
  immediately. Default is false.

### EXAMPLE

You can specify one or more schemas in the call to repset_add_all_seqs.
The first command adds the sequences in the 'public' schema to the 'default'
replication set:

```sql
postgres=# SELECT spock.repset_add_all_seqs('default', ARRAY['public']);
-[ RECORD 1 ]-------+--
repset_add_all_seqs | t
```

The following command adds all sequences in the schemas named 'public' and 'alice' to the 'default' replication set:

```sql
postgres=# SELECT spock.repset_add_all_seqs('default', ARRAY['public', 'alice'],true);
-[ RECORD 1 ]-------+--
repset_add_all_seqs | t
```
