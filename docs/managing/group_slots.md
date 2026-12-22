# Group Replication Slots

Group replication slots are internally managed replication slots that track the
oldest safe WAL position for an entire Spock replication group. Modeled after
BDR/PGD-style group slots, they let a node retain the WAL that any active or
relevant downstream member of the group might still need, and release it only
once every required member has confirmed durable progress for the current
membership generation.

Each Spock database maintains exactly **one** local, **inactive** logical
replication slot for its group. The slot is never streamed; it exists purely to
pin (retain) WAL at the group-safe horizon.

> **Operational rule:** group slots are managed by Spock. **Never** drop a group
> slot manually with `pg_drop_replication_slot()`. Doing so can discard WAL that
> other group members still require. Use [`spock.repair_group_slot()`](#spockrepair_group_slot)
> for recovery instead.

## Enabling the feature

Group slots are **disabled by default** and can be enabled without changing any
existing replication behaviour. Configure them with the following GUCs (all are
`PGC_SIGHUP`, so a configuration reload is enough and no restart is needed):

| GUC | Default | Description |
|-----|---------|-------------|
| `spock.group_slots_enabled` | `off` | Master switch. When `on`, each Spock database maintains a group slot. When `off`, no group slot is created and normal replication behaviour is unchanged. |
| `spock.group_slots_worker_interval` | `5s` | How often the per-database group-slot worker recomputes the group-safe horizon. The slot itself is moved less often; see [How it works](#how-it-works). |
| `spock.group_slots_progress_staleness_timeout` | `60s` | If a required member has not reported fresh progress within this interval, advancement is refused and the reason recorded. |
| `spock.group_slots_safety_mode` | `strict` | `strict` refuses any unsafe advancement or repair. `repair` additionally allows guarded recreation/relink of a damaged slot. `off` keeps metadata up to date but never advances the slot. |

Example:

```sql
ALTER SYSTEM SET spock.group_slots_enabled = 'on';
SELECT pg_reload_conf();
```

## How it works

* The worker is started by the manager of the database. A database whose
  node has no subscription has no manager until the feature is enabled:
  enabling it, with a reload, makes the supervisor start one, and creating a
  node while it is enabled does the same.
* When a node is created (or on the worker's first tick after enabling the
  feature), Spock seeds durable metadata and the background worker creates the
  inactive group slot. The name is deterministic: the reserved `spkgrp_`
  prefix plus hashed database and node names, the same shortening used for
  subscription slots. Call [`spock.local_group_slot_name()`](#spocklocal_group_slot_name)
  rather than guessing the literal. The `spkgrp_` prefix deliberately does
  **not** match the `spk_*` pattern used to clean up per-subscription slots, so
  ordinary subscription/node cleanup never removes a group slot.
* A per-database background worker periodically computes the **safe LSN** as the
  minimum `confirmed_flush_lsn` over local logical slots whose plugin is
  `spock_output` or `spock` and whose name matches `spk_%` (subscription
  slots). The group slot itself is excluded. If none exist, the horizon is
  `pg_current_wal_lsn()`. Advancement happens only when it is safe: a leftover
  or slow subscription slot pins the horizon until it is removed or catches up.
  `spock.progress` is used only to decide `stale_progress`, not to compute the
  LSN.
* The worker moves the slot when the safe LSN is in a later WAL segment than
  the slot, and otherwise once a minute. PostgreSQL removes WAL a segment at a
  time, so moving the slot inside one segment frees nothing, while every move
  decodes the WAL in between and writes two lines to the server log.
* All state (safe LSN, freeze LSN, membership generation, node state, blocked
  reasons, per-member progress) is stored in durable catalog tables
  (`spock.group_slot_state`, `spock.group_slot_membership`,
  `spock.group_slot_member_progress`), so decisions survive restarts without
  relying on shared memory. The worker writes these tables only when
  something in them changes, and `spock.group_slot_state` at least once a
  minute. A group with no changes therefore produces no WAL of its own, and
  the LSNs in `spock.group_slot_state` can be up to a minute behind the slot.
  The slot's own position is in `pg_replication_slots`, and
  `spock.group_slot_status()` shows both.

### What the group slot does and does not do

The group slot never holds more WAL than the slowest subscription slot on the
node already holds. It does not make a slow subscriber cheaper: that
subscriber's own slot still keeps the WAL it has not confirmed.

What it adds is protection at the times when a subscription slot is not
there to do the job:

* A member is down or cut off and its subscription slot has been dropped,
  for example by `spock.sub_drop()` on the other side or by cleanup after a
  failure. While the member is still in `spock.node` and its progress is
  stale, the group slot stays where it is.
* A node is joining or parting. Between the `begin` and `complete` calls
  below, the group slot does not move.

### Cost

* Moving a logical slot means decoding the WAL between its old and its new
  position, as a subscriber would, without sending anything. This is one more
  pass over the WAL of the database. A large transaction is spilled to disk
  under `pg_replslot` while it is decoded, as for any logical slot.
* The group slot is an ordinary slot for the server. If
  `max_slot_wal_keep_size` is set and the slot falls further behind than
  that, the server invalidates it. The worker then reports `slot_invalidated`
  and the slot has to be made again with `spock.repair_group_slot()`.
* The slot keeps catalog rows from being vacuumed for as long as it is
  behind, like any logical slot.

### When advancement is refused

The worker never advances the group slot when any of the following holds. The
reason is recorded in `spock.group_slot_state.blocked_reason` and surfaced by
[`spock.group_slot_status()`](#spockgroup_slot_status):

| `blocked_reason` | Meaning |
|------------------|---------|
| `join_in_progress` | A node is joining; the horizon is held so the joining node has a stable base point. |
| `part_in_progress` | A node is parting; the slot is frozen at the part boundary. |
| `unknown_node_state` | A member is in an unknown lifecycle state. |
| `stale_progress` | A required member has not reported fresh progress within the staleness timeout. |
| `membership_generation_mismatch` | The cluster has not converged on a single membership generation. |
| `missing_slot_state` | The physical slot is gone, or the `group_slot_state` row is missing. Repair is required. The enabled worker does **not** recreate a previously existing slot in `strict` mode. |
| `slot_invalidated` | The server invalidated the slot because it fell further behind than `max_slot_wal_keep_size`. The WAL it held is gone. Repair is required. |
| `safety_mode_off` | `spock.group_slots_safety_mode = off`; metadata is maintained but the slot is not advanced. |

## Zero-downtime node addition and removal

The lifecycle functions below exist so that adding or removing a node cannot
discard WAL the operation still needs. They are **not wired into any workflow
on this branch**. A caller (an orchestration script, or an operator) invokes
them explicitly:

* **Adding a node**: call `spock.group_slot_begin_join()` on the source once
  the new node is registered. Group-slot advancement pauses, so the group-safe
  horizon is retained as a stable base point for the joining node. Once the new
  node is a full, bidirectionally replicating member, call
  `spock.group_slot_complete_join()` to resume advancement.
* **Removing a node**: call `spock.group_slot_begin_part()` before the
  departing node's slots are torn down. It freezes the group slot where it
  is, so the retained WAL covers the part. After the node is gone, call
  `spock.group_slot_complete_part()` to advance to the next generation, clear
  the freeze, and resume advancement. Because each node maintains its own group
  slot, run the same call on every other remaining node:

  ```sql
  SELECT spock.group_slot_complete_part('<removed_node_name>');
  ```

## Functions

### spock.local_group_slot_name

```sql
spock.local_group_slot_name() -> name
```

Returns the deterministic group slot name for the current database and local
node (`spkgrp_` plus hashed database and node names), or `NULL` when the
current database is not a Spock node. Always read the name from this function;
do not construct it by concatenating the raw database and node names.

### spock.group_slot_status

```sql
spock.group_slot_status()
```

Returns a single row describing the local group slot: `slot_name`,
`membership_generation`, `node_state`, `safe_lsn`, `freeze_lsn`,
`last_advanced_lsn`, `blocked_reason`, `repair_required`, `slot_present`,
`restart_lsn`, `confirmed_flush_lsn`, `updated_at`, `required_members`, and
`stale_members`. Use it to inspect the current horizon and any blocked reason.

### spock.advance_group_slot

```sql
spock.advance_group_slot(target_lsn pg_lsn DEFAULT NULL, force boolean DEFAULT false) -> pg_lsn
```

Performs a controlled manual advancement to `target_lsn` (or the computed
group-safe horizon when `NULL`). Even with `force`, hard blockers
(`join_in_progress`, `part_in_progress`, `unknown_node_state`,
`membership_generation_mismatch`, `missing_slot_state`) are never bypassed.
Soft blockers (`stale_progress`, `safety_mode_off`) and advancing past the
group-safe horizon require both `force = true` **and** a non-strict
`spock.group_slots_safety_mode`. Returns the LSN the slot was advanced to.

### spock.repair_group_slot

```sql
spock.repair_group_slot(mode text DEFAULT 'recreate') -> text
```

Safely repairs a damaged group slot.

* `relink`: re-synchronizes metadata to the deterministic slot name and adopts
  an existing slot. Always safe.
* `recreate`: recreates a **missing** slot, or one that the server has
  invalidated. Because recreation starts
  protection at the current WAL position and therefore drops protection for
  older WAL, it is refused in `strict` safety mode. A non-strict mode (`repair`,
  or `off`) allows it; use `repair` in production, then switch back to
  `strict`. A warning is logged when it runs. The group-slot worker does not
  recreate a previously existing slot while `strict` is set.

Returns `relinked`, `recreated`, `already_present`, or `missing_slot`.

### spock.group_slot_complete_part

```sql
spock.group_slot_complete_part(parting_node_name name) -> bigint
```

Finalizes the removal of a node: advances the membership generation,
clears the part freeze, and resumes advancement. Because each node keeps
its own group slot, run it once on every remaining node, passing the
removed node's name. Returns the new membership generation.

It is also safe to call after the departing node has already been dropped
from `spock.node`: the name is then resolved through the membership rows,
which is the ordinary case when a node is lost rather than parted cleanly.

### spock.drop_group_slot

```sql
spock.drop_group_slot() -> boolean
```

Drops the group slot of the local node and deletes its state. It is refused
while `spock.group_slots_enabled` is on. Use it after turning the feature
off; see [Turning the feature off](#turning-the-feature-off). Returns `true`
when no group slot is left, and `false` with a warning when the slot is in
use at that moment; call it again then.

Maintenance functions (`advance_group_slot`, `repair_group_slot`,
`drop_group_slot`, the join/part lifecycle functions) are `REVOKE`d from
`PUBLIC`. Superusers can call them. To
let a monitoring or operations role call them, `GRANT EXECUTE` on the specific
function. `spock.group_slot_status()` and `spock.local_group_slot_name()` remain
executable by PUBLIC.

## Turning the feature off

Setting `spock.group_slots_enabled` to `off` stops the worker. It does not
drop the slot: the slot stays where it was, nothing moves it any more, and
it holds WAL until the disk is full. After turning the feature off, drop the
slot on each node:

```sql
ALTER SYSTEM SET spock.group_slots_enabled = 'off';
SELECT pg_reload_conf();
SELECT spock.drop_group_slot();
```

Turning the feature on again later starts a new slot at the WAL position of
that moment.

## Physical standbys and failover

The group slot is not copied to a physical standby. After a failover the
promoted node has the group-slot state but no slot, so the worker reports
`missing_slot_state` and, in `strict` mode, does not make a new slot on its
own. Set `spock.group_slots_safety_mode` to `repair`, run
`spock.repair_group_slot('recreate')`, and set the mode back to `strict`.
Protection starts again at the WAL position of the new slot.

## pg_upgrade

From PostgreSQL 17, `pg_upgrade` refuses a cluster in which a logical slot
has WAL that it has not consumed. The group slot can be up to a minute
behind even on a healthy group. Before `pg_upgrade`, turn the feature off
and drop the slot as shown above, and turn it on again on the new cluster.

## Backward compatibility

When `spock.group_slots_enabled` is `off` (the default), no group slot is
created and replication behaves exactly as before. Existing deployments upgrade
transparently; the group-slot catalog objects are added by the extension
upgrade and remain dormant until the feature is enabled.
