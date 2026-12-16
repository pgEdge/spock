## NAME

`spock.spock_version()`

### SYNOPSIS

```sql
`spock.spock_version ()`
```

### DESCRIPTION

Returns the Spock version in a human-readable major/minor form (for example, `6.0.0`).

### EXAMPLE

```sql
postgres=# SELECT spock.spock_version();
 spock_version
---------------
 6.0.0
(1 row)
```
