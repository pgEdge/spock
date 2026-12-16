## NAME

`spock.repset_remove_seq ()`

### SYNOPSIS

```sql
spock.repset_remove_seq (
    set_name name,
    relation regclass)
```

### RETURNS

- true if the sequence was successfully removed from the replication set.
- Raises an ERROR if the sequence is not a member of the replication
  set, or if the call has invalid parameters or insufficient
  privileges.

### DESCRIPTION

Removes a sequence from an existing Spock replication set.

After removal, changes to the sequence value are no longer replicated to
subscribers of the replication set.

This function updates metadata stored in the Spock catalogs and does not
modify PostgreSQL configuration.

Spock doesn't check for superuser privileges in this function. Any role with
`USAGE` on schema `spock` can call it; by default, only superusers have that
privilege.

### ARGUMENTS

The function accepts the following arguments:

- `set_name` - The name of an existing replication set.
- `relation` - The sequence to remove, specified as a regclass (for example,
  'public.my_sequence').

### EXAMPLE

Remove a sequence (public.orders_id_seq) from a replication set (demo_repset):

```sql
postgres=# SELECT spock.repset_remove_seq('demo_repset', 'public.orders_id_seq');
 repset_remove_seq
-------------------
 t
(1 row)
```
