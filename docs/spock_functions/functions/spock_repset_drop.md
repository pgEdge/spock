## NAME

spock.repset_drop()

### SYNOPSIS

```sql
spock.repset_drop (set_name name, ifexists boolean)
```

### RETURNS

- true if the replication set was successfully dropped.

- false if the replication set does not exist and ifexists is true.

- ERROR if the replication set does not exist and ifexists is false.

### DESCRIPTION

Drops an existing replication set.

This function removes a replication set from the Spock configuration. When
a replication set is dropped, all table, sequence, and DDL memberships
associated with it are removed. However, the actual tables and sequences
themselves remain in the database - only their association with the
replication set is deleted.

A subscription that references the dropped replication set stops with an
error and stays down until a replication set with the same name is created
again on the provider, or until the set is removed from the subscription
with spock.sub_remove_repset(). When the set is created again, the
subscription resumes and the provider logs a warning.

Creating the set again does not restore its tables and sequences; each has
to be added back, for a table with spock.repset_add_table(). Changes made to
a table while the set did not exist, or after the set was created again but
before the table was added back, are not replicated through this set.
Adding the table back does not resynchronize it unless synchronize_data is
set to true. A table that is also in another replication set of the
subscription keeps replicating through that set.

The ifexists parameter controls error-handling behavior for the function;
when set to true, the function returns false if the replication set does not
exist instead of raising an error. This is useful in situations where the
replication set may or may not be present.

This function modifies the Spock catalogs but does not modify any user data
or the Postgres server configuration.

### ARGUMENTS

The function accepts the following arguments:

- `set_name` - The name of the replication set to drop.
- `ifexists` - If true, the function returns false instead of raising an error
  when the replication set does not exist. Defaults to false.

### EXAMPLE

The following command drops a replication set named demo_repset; it does not
raise an error if the set does not exist:

```sql
postgres=# SELECT spock.repset_drop('demo_repset', true);
 repset_drop
-------------
 t
(1 row)
```
