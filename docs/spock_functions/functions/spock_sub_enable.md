# spock.sub_enable

The `spock.sub_enable()` function enables a subscription and reconnects to the
provider.

## Synopsis

```sql
spock.sub_enable(subscription_name name, immediate boolean)
```

## Description

The `spock.sub_enable()` function enables a subscription.

## Arguments

The function accepts the following arguments:

- `subscription_name` - The name of an existing subscription.
- `immediate` - If `true`, the function raises an error when you call it
  inside a transaction block; it has no other effect. In either case, the
  subscription starts after the transaction commits. The default is `false`.

## Example

In the following example, the `spock.sub_enable()` function enables a
subscription named `sub_n1_n2`:

```sql
SELECT spock.sub_enable('sub_n1_n2');
 sub_enable
-------------
 t
(1 row)
```
