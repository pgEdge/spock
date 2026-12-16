## NAME

spock.repset_add_all_tables()

### SYNOPSIS

spock.repset_add_all_tables (set_name name, schema_names text[],
synchronize_data boolean)

### RETURNS

  - true when the call completes. The function skips unlogged and
     temporary tables and system relations in the named schemas, so `true`
     doesn't mean that every table was added.

  - The function raises an error instead of returning false if the call has
    invalid parameters or the operation fails.

### DESCRIPTION

Adds all existing tables from the specified schemas to a replication set.

This function registers all table objects found in the given schemas with the
specified replication set. Only tables that exist at the time of execution
are added; tables created afterward must be added separately using
spock.repset_add_table().

The synchronize_data parameter controls whether existing table data is
immediately synchronized to subscribers. When set to true, Spock queues a
copy of each table that the call adds, other than partitions, for the
subscribers of the set; tables already in the set aren't copied again.

This function writes metadata into the Spock catalogs to track which tables
are part of the replication set.

Spock doesn't check for superuser privileges when you run this command;
access is controlled by privileges on schema `spock`. By default, only
superusers and the role that created the extension can use that schema. You
also need `USAGE` on each schema in `schema_names`.

### ARGUMENTS

set_name

    The name of an existing replication set.

schema_names

    An array of schema names from which all tables will be added.

synchronize_data

    If true, synchronize existing table data to all subscribers
    immediately. Default is false.

### EXAMPLE

Specify the names of one or more schemas in an array to add all of the
tables in the schemas to the specified replication set; the following
command adds all of the tables in the public schema to the default
replication set:

    postgres=# SELECT spock.repset_add_all_tables('default', ARRAY['public']);
    -[ RECORD 1 ]---------+--
    repset_add_all_tables | t

