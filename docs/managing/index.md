# Managing a Spock Installation

The Spock extension is a powerful addition to any PostgreSQL installation; management features of the Spock extension allow you to seamlessly:

* [replicate partitioned tables](partition_mgmt.md).
* create logical [row-based data filters](filtering.md).
* set a node to [read-only mode](read_only.md), which blocks writes from every
  role, including superusers.
* use a [trigger](repset_trigger.md) to manage replication set membership.
* use [Snowflake sequences](snowflake.md) for sequence management in a distributed cluster.
* use [the Lolor extension](lolor.md) to replicate large objects.
* enable [automatic DDL replication](spock_autoddl.md).
