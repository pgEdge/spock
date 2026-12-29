## NAME

spock.get_country()

### SYNOPSIS

spock.get_country ()

### RETURNS

The country code configured for the node as text, or `??` if not set.

### DESCRIPTION

An explicit `spock.country` setting takes precedence. Reload the server
configuration to apply changes to this setting. With the default value
`??`, the function returns the local node's country from `spock.node`,
set for example by `spock.node_create`. If neither source supplies a
country, it returns `??`.

This function does not modify any data.

### ARGUMENTS

This function takes no arguments.

### EXAMPLE

If neither source supplies a country, the function returns:

    postgres=# SELECT spock.get_country();
     get_country
    -------------
     ??
    (1 row)

If spock.country is set to `US`, the function returns:

    postgres=# SELECT spock.get_country();
     get_country
    -------------
     US
    (1 row)