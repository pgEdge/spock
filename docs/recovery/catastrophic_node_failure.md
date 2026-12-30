# Recovering from Catastrophic Node Failure

Suppose your cluster is running smoothly with five nodes — n1, n2, n3, n4,
and n5 — all connected using Spock logical replication. Node n1 sends
transactions to the other four nodes. Then something goes wrong: perhaps
because of network delay, n2 has not yet received all of the transactions
that n3, n4, and n5 have already applied. Before n2 can catch up, n1
crashes. You are left with n2 lagging behind the others, and no way for 
it to get the missing data from n1. This is a **catastrophic node failure**
scenario.

Depending on how you run your cluster, more than one node may accept
writes. Later in this document, we also show a multiple-node failure
example where a second node had also originated transactions before
failing.

In the following sections, we'll walk through how to recover a node using
Spock for replication with the
[Active Consistency Engine (ACE)](https://github.com/pgEdge/ace). In each 
scenario, we use a fully synchronized node as our source of truth. ACE
repairs the missing data and can keep the original commit timestamp of each
repaired row, with a replication origin named after the failed node, so that
conflict resolution stays correct and your cluster remains consistent.

This document covers two cases:

- **single node failure** (one node fails and another is lagging) 
- **multiple node failure** (two or more nodes fail and one or more survivors
  are behind). 

The same idea applies in both cases; you identify what is missing on the
surviving node(s), then repair the nodes using a node with complete data, 
preserving the origin ID and timestamp for every repaired row.


## Single Node Failure vs. Multiple Node Failure

The following diagrams show the two scenarios and how to recover.

### Scenario 1: One Node has Failed, and One Node is Lagging

In our first example, one node (n1) fails, while another node (n2) is lagging
behind because it did not receive all of that node's transactions. The other
survivors (n3, n4, n5) have complete data.

```mermaid
flowchart LR
  subgraph failed [Failed]
    N1[n1 failed]
  end

  subgraph behind [Behind]
    N2[n2 missing rows from n1]
  end

  subgraph source [Source of truth]
    N3[n3 complete]
    N4[n4 complete]
    N5[n5 complete]
  end

  N1 -.->|was replicating to| N2
  N3 -->|recover from| N2
```

**Implementing a Recovery**

* Node n1 has failed.
* Node n2 is lagging.

Our source of truth has to be: n3, n4, or n5

First, on our survivor (n2), and for each table, run:

  `table-diff --against-origin n1 --until <n1_failure_time>`

Then, on our survivor (n2), for each table with differences, run the ACE
`table-repair` command, specifying the `--recovery-mode`,
`--source-of-truth n3`, and `--preserve-origin` options.

Finally, when every table matches, use Spock commands to drop the
subscriptions from n1 and then drop node n1 from the cluster. ACE reads the
failed node's Spock subscription and node records during the repair, so
clean up only after the repair is complete.

These steps ensure that n2 contains all of the rows that originated on n1.

> **Note:** These are high-level steps. Detailed instructions for each step,
> including exact commands and options, are provided later in this document
> starting at [Phase 1: Assess the Damage](#phase-1-assess-the-damage). In
> some cases, tables may still show differences after an initial repair; see
> the [Troubleshooting](#troubleshooting) section for guidance.

### Scenario 2: Multiple Nodes have Failed, and One Node is Lagging

In our next example, we'll assume multiple nodes have failed (for our example,
we'll use n1 and n4). If two (or more) nodes fail, leaving one or more survivors, 
the damaged survivor (node n2 is lagging, but not down) may be missing rows that 
originated from either n1 or n4. To recover, pick one fully synchronized survivor as
*the* source of truth (we'll use n3) and recover n2, adding data from *both*
n1 and n4.

In this example, we'll assume n4 was also accepting writes before it failed,
so some rows in the cluster have an origin ID of n4.

```mermaid
flowchart LR
  subgraph failed [Failed]
    N1[n1 failed]
    N4[n4 failed]
  end

  subgraph behind [Behind]
    N2[n2 missing rows from n1 and n4]
  end

  subgraph source [Source of truth]
    N3[n3 complete]
    N5[n5 complete]
  end

  N1 -.->|was replicating to| N2
  N4 -.->|was replicating to| N2
  N3 -->|recover n2 for both n1 and n4| N2
```

**Implementing a Recovery**

* Nodes n1 and n4 have failed.
* Node n2 is lagging.

Our source of truth has to be: n3 or n5

First, for each table, run the `table-diff` command against n1 with the
`--against-origin` and `--until` options, and repair n2 with `table-repair`
using `--recovery-mode`, `--source-of-truth n3`, and `--preserve-origin`:

  `table-diff --against-origin n1 --until <time_after_n1_failure>`

Then, after every n1 repair is complete, run the diff against n4 and repair
n2 again with the new diff files:

  `table-diff --against-origin n4 --until <time_after_n4_failure>`

Run the n4 diffs after the n1 repairs; a repair from an n4 diff taken
earlier can delete rows that the n1 repair just restored.

Each run that finds differences writes its own diff file. ACE names the file
with the time to the second, so wait one second between diffs of the same
table; otherwise the second file replaces the first.

Finally, when every table matches, drop the subscriptions from n1 and n4,
and then drop both nodes from the cluster.

These steps will ensure n2 contains all of the rows that originated on n1 and
n4, with the commit timestamp preserved for each.

!!! note

    In the case of a multiple-node failure, you run diff and repair once per 
    failed origin. For each table, that means one diff (and one repair) for n1
    and then one diff (and one repair) for n4. The source of truth (n3) is the
    same for all repairs.

### Implementing Repairs in Both Cases

```mermaid
flowchart TD
  subgraph single [Single node failure]
    S1[n1 fails, n2 behind]
    S2[Diff vs n1. Repair n2 from n3. Then drop n1.]
    S1 --> S2
  end

  subgraph multi [Multiple node failure]
    M1[n1 and n4 fail, n2 behind]
    M2[Diff vs n1. Repair n2 from n3 for n1 rows.]
    M3[Then diff vs n4. Repair n2 from n3 for n4 rows.]
    M4[Then drop n1 and n4.]
    M1 --> M2 --> M3 --> M4
  end
```

In both cases, you complete the following steps:

1. Run table-diff on all tables, once per failed origin in the multiple-node
   case.
2. Run table-repair with `--preserve-origin` and a single source of truth,
   so that the origin ID and commit timestamp are preserved for each
   repaired row. In the multiple-node case, finish the repairs for one
   failed origin before you run the diffs for the next.
3. Clean up the failed node or nodes in Spock.

---

## What Happens in a Catastrophic Node Failure of a Single Node

When one node fails mid-replication, some of its transactions may have been
applied on some subscribers but not others. In our single-failure example:

- **n1** has failed and is no longer available.
- **n2** received fewer transactions from n1 (for example, due to network
  delay) and is behind.
- **n3**, **n4**, and **n5** received all of n1's transactions and are
  fully synchronized.

You need to bring n2 back in line with n3, n4, and n5. ACE does this by
comparing tables across the surviving nodes, focusing only on data that
originated from n1 and was committed before the failure. It then repairs n2
using a chosen source of truth (in our example, n3). When you use the
`--preserve-origin` option, ACE keeps each repaired row's **commit
timestamp** (to microsecond precision) and writes the row with a replication
origin named `node_n1`, which ACE creates on the repaired node. That origin
isn't Spock's node ID for n1, so an `--against-origin n1` diff run after the
repair doesn't recognize the repaired rows; Phase 4 validates them with a
full-table diff.

The following diagram shows the state at the moment of failure of our single
node, n1:

```mermaid
sequenceDiagram
    participant N1 as n1 (failed)
    participant N2 as n2 (behind)
    participant N3 as n3 (up to date)
    participant N4 as n4 (up to date)
    participant N5 as n5 (up to date)

    Note over N1: Sends transactions to all

    rect rgb(230, 240, 255)
      N1->>N2: Partial replication (e.g. 3 of 5)
      N1->>N3: Full replication (all 5)
      N1->>N4: Full replication (all 5)
      N1->>N5: Full replication (all 5)
    end

    N1--xN1: Crash (n1 offline)

    Note over N2: Missing rows from n1
    Note over N3..N5: Complete - use as source of truth
```

## Before You Begin

Before you start the recovery process, make sure you have the following in
place:

- **ACE installed and configured** on a host that can reach your surviving
  nodes. ACE is used to compare and repair table data across nodes. For
  building, installing, and configuring ACE, see the [ACE repository](https://github.com/pgEdge/ace)
  and its [documentation](https://github.com/pgEdge/ace/tree/main/docs)
  (including [configuration](https://github.com/pgEdge/ace/blob/main/docs/configuration.md)).
- **Access to your surviving nodes** (n2, n3, n4, and n5). You'll need to
  run ACE commands and, for Spock cleanup, connect to each node with a
  Postgres client.
- **The time when the failed node (or nodes) failed.** You'll use a time at
  or after the failure as a cutoff when running ACE; an earlier time can make
  the repair delete good rows. Phase 1 shows how to choose it.
- **Origin tracking enabled.** Your Spock cluster should have
  `track_commit_timestamp = on` in Postgres so that ACE can use commit
  timestamps and origin ID for recovery and for preserving them when
  repairing rows.

!!! note

    Recovery is a multi-step process. Take your time, and run the
    validation steps so you can confirm that all tables match before
    resuming normal operations. To preserve the origin ID and commit
    timestamp for repaired rows, include the `--preserve-origin` flag
    with every table-repair command in Phase 3. In some cases, tables
    may still show differences after an initial repair (for example, if
    writes occurred during the diff or repair). The
    [Troubleshooting](#troubleshooting) section at the end of this
    document covers the most common causes and how to resolve them.

## Overview of the Recovery Workflow

Recovery has five main phases; complete the phases in the following order:

1. Assess the damage: check replication status and identify which nodes are
   behind and which are fully synchronized.
2. Identify all missing data: run ACE table-diff on every replicated table to
   see which tables have differences and what is missing on n2.
3. Repair all affected tables: for each table that has differences, run ACE
   table-repair using n3 (or your chosen node) as the source of truth. Use
   `--preserve-origin` so that the origin ID and commit timestamp are
   preserved for every repaired row.
4. Validate: run table-diff again on all tables to confirm that n2 matches
   the other survivors.
5. Clean up Spock: drop the subscriptions from the failed node, remove the
   failed node from the cluster, and drop the replication origin that ACE
   created for the failed node.

Clean up Spock last. ACE reads the failed node's Spock subscription and node
records to choose a source of truth and to find the original commit LSN;
after `spock.sub_drop()` and `spock.node_drop()` remove them, recovery mode
can't choose a source of truth by itself, and repaired rows lose their
original commit timestamps.

Because n2 might be missing data from more than one table, you must check
all of your tables, not just one. The sections below walk you through
each phase and show you the commands to run.

---

## Phase 1: Assess the Damage

Connect to your surviving nodes and check replication status. You need to
confirm which nodes are behind and which have all of the data. Use
[`spock.sub_show_status()`](../spock_functions/functions/spock_sub_show_status.md)
to see the status of each subscription.

For example, connect to n2 and run the following query:

```sql
SELECT subscription_name, status, provider_node
  FROM spock.sub_show_status();
```

The output looks like this:

```
 subscription_name | status      | provider_node
-------------------+-------------+---------------
 sub_n2_n1         | down        | n1
 sub_n2_n3         | replicating | n3
```

In this output, `sub_n2_n1` is `down` because n1 has failed; the
subscriptions to n3, n4, and n5 (not shown) are healthy. The status doesn't
show which survivor is behind. Every survivor's subscription to n1 can show
`down`, and a survivor whose subscription uses `apply_delay` can show
`replicating` while it is behind.

To find the survivor that is behind, compare the position that each survivor
applied from n1. Each subscription records this position in a replication
origin that has the same name as the subscription's slot. Run the following
query on each surviving node:

```sql
SELECT s.sub_name, s.sub_replication_sets, o.remote_lsn,
       (SELECT bool_and(l.sync_status = 'r')
          FROM spock.local_sync_status AS l
         WHERE l.sync_subid = s.sub_id) AS sync_complete
  FROM spock.subscription AS s
  JOIN spock.node AS n ON n.node_id = s.sub_origin
  LEFT JOIN pg_replication_origin_status AS o
    ON o.external_id = s.sub_slot_name
 WHERE n.node_name = 'n1';
```

!!! hint

    A row with an empty `remote_lsn` means that the subscription has no
    recorded position; it never initialized, or its replication origin is
    missing. Investigate that survivor before you choose a source of truth,
    and don't choose it as the source.

The query returns one row for each subscription from n1, with the replication
sets that it subscribes to. A survivor can have more than one subscription from
n1, for example one for each replication set, so match the rows across
survivors by replication set and compare each set separately; a survivor can be
ahead for one replication set and behind for another. The `remote_lsn` column
is the position in n1's WAL of the last transaction from n1 that the
subscription applied, so you can compare it across survivors. A survivor with a
lower value than the others is behind; the survivors with the highest value
received the most of n1's transactions. Choose as the source a survivor that
has the highest `remote_lsn` for every replication set that n1 replicates; a
survivor with no row for a set has no recorded position for that set, so its
`remote_lsn` can't show that it has that set's changes. If no survivor does,
reconcile the survivors for the sets where they differ before you choose one.
For applied transactions, the replication origin advances in the same commit
as the data. During the initial table copy,
Spock advances the origin to the copy's snapshot position before it copies the
data, so a survivor that is still copying can show the highest position while
it is missing rows. The `sync_complete` column is `t` only when the
subscription and each of its tables have finished synchronizing; don't choose
a survivor whose subscription from n1 hasn't finished its initial sync as the
source of truth. In a multiple-node failure, run the query once for each
failed node, replacing `n1` with that node's name, and choose a survivor that
has the highest `remote_lsn` for all of them.

Don't use `spock.progress` for this comparison. Spock writes it at most once a
second and skips the final write when the connection to n1 fails, so a
survivor can show a lower position than it applied. Don't use
[`spock.lag_tracker`](../monitoring/lag_tracking.md) either. After n1 fails,
nothing more arrives from n1, so `replication_lag_bytes` stops changing and
`replication_lag` keeps growing on every survivor; a survivor that is behind
can show zero `replication_lag_bytes`. If a subscription uses `apply_delay`,
compare after the delay has passed. A higher position doesn't prove a survivor
has every row; before you choose the source of truth, check
`spock.exception_log` on each survivor for n1 transactions that were discarded,
and reconcile those rows by hand if you find any.

Determine when the failed node (or nodes) failed. You'll use this time as the
`--until` cutoff for the ACE commands in Phases 2 and 3. Use a time at or
after the failure, never before it. Nothing from n1 commits after it fails,
so a later time is safe. An earlier time leaves out n1's last transactions,
and the recovery repair can then delete those rows from the nodes it repairs.
Spock records n1's commit timestamps from n1's clock, so if you take the
failure time from logs or monitoring on another host, round it up and add a
margin for clock differences. The simplest safe value is the current time
plus five minutes when you start Phase 2; the margin covers clocks that NTP
keeps in sync and the fractional seconds that the format drops, so use a
larger margin if your clocks can differ by more. In a multiple-node failure,
take it after the last failed node has stopped. On Linux, the following
command prints that time:

```bash
date -u -d '+5 minutes' +%Y-%m-%dT%H:%M:%SZ
```

---

## Phase 2: Identify All of the Missing Data

To recover n2, you need to know **which tables** have differences and
**what** is missing. ACE's
[`table-diff`](https://github.com/pgEdge/ace/tree/main/docs/commands/diff)
command compares table data across nodes. When you run it with
`--against-origin n1` and `--until <timestamp>`, it limits the comparison
to rows whose origin ID is n1 and whose commit timestamp is at or before
that time—exactly what you need after n1 has failed.

You must run `table-diff` for **every** table that is replicated in your
cluster. If you only run it for one table, you might repair that table but
leave others out of sync.

### Step 1: Get a List of All Tables to Check

First, get the list of tables that participate in replication. You can get
this from Spock replication sets. Connect to any surviving node (for
example, n3) and run:

```sql
SELECT nspname, relname, set_name
  FROM spock.tables
 WHERE set_name IS NOT NULL
 ORDER BY nspname, relname;
```

The `spock.tables` view lists every table with the replication set it
belongs to; tables that are not in a replication set have a `NULL`
`set_name`. Alternatively, you can list all tables in the schema you
replicate:

```sql
SELECT schemaname, tablename FROM pg_tables WHERE schemaname = 'public'
ORDER BY tablename;
```

Use this list for the next step. In the examples below, we'll use tables
like `customers`, `orders`, and `products`; replace these with your actual
schema and table names.

### Step 2: Run table-diff on Every Table

For **each** table in your list, run ACE table-diff with the failed node as
the origin and your failure timestamp as the cutoff. Replace
`2026-02-11T14:30:00Z` with the time when n1 failed, and replace
`mycluster` with your ACE cluster name.

For a single table (for example, `public.customers`):

```bash
./ace table-diff \
  --nodes n2,n3,n4 \
  --against-origin n1 \
  --until 2026-02-11T14:30:00Z \
  --output json \
  mycluster public.customers
```

What these options do:

- `--nodes n2,n3,n4` – Compare n2 with two nodes that have full data.
  `table-diff` compares at most three nodes in one run; to check n5 as
  well, run the command again with `--nodes n2,n3,n5`. Every `--nodes`
  list must include the survivor that you chose in Phase 1, because
  `table-repair` acts only on the rows captured in the diff file, and
  together the lists must cover every survivor. For example, if you chose
  n5, run the diff with `--nodes n2,n3,n5` and again with
  `--nodes n2,n4,n5`.
- `--against-origin n1` – Only consider rows whose origin ID is n1, so you
  don't mix in later local writes on the survivors.
- `--until 2026-02-11T14:30:00Z` – Only consider rows committed at or
  before this time (use RFC3339 format). Use a time at or after n1's
  failure, never before it, as described in Phase 1.
- `--output json` – Writes a diff report to a JSON file that you'll use for
  repair.

ACE returns a diff file with a name that contains the schema and table name;
for example, `public_customers_diffs-20260211143000.json`. ACE writes the
file to the current directory only when it finds differences, and names it
with the time to the second, so a second diff of the same table in the same
second replaces the first. Wait at least one second between diffs of the same
table, or rename each file before you run the next diff. Repeat the diff
command for every other table; for example:

```bash
./ace table-diff \
  --nodes n2,n3,n4 \
  --against-origin n1 \
  --until 2026-02-11T14:30:00Z \
  --output json \
  mycluster public.orders

./ace table-diff \
  --nodes n2,n3,n4 \
  --against-origin n1 \
  --until 2026-02-11T14:30:00Z \
  --output json \
  mycluster public.products
```

### Step 3: Review the Diff Reports

After running table-diff on all tables, check the output. ACE will report
whether each table has differences. For tables that **do** have differences,
note the name of the diff file (it will include the table name and a
timestamp). You'll use those files when you perform the repair steps. Tables
that have no differences don't need repair. If a survivor was created from a
physical backup of n1, the rows n1 wrote before that survivor was promoted
carry the survivor's own origin, so the diff lists them for that node; the
repair rewrites them with n1's origin and doesn't change their data.

If you have a multiple node failure (e.g. n1 and n4 both failed), run 
table-diff once per failed origin per table. For example, if your survivors 
are n2, n3, n5, run the following diff for each table now, and repair with
these files in Phase 3:

```bash
# Rows that originated from n1
./ace table-diff --nodes n2,n3,n5 --against-origin n1 \
  --until 2026-02-11T14:40:00Z --output json mycluster public.customers
```

Run the diffs for rows that originated from n4 in Phase 3, after you have
repaired every table for n1:

```bash
# Rows that originated from n4
./ace table-diff --nodes n2,n3,n5 --against-origin n4 \
  --until 2026-02-11T14:40:00Z --output json mycluster public.customers
```

Each repair works only from its diff file, which records the rows on each
node when the diff ran. A repair for n4 from a diff taken before the n1
repairs can delete rows that the n1 repair just restored, and the n1 repair
can delete rows that n4 updated last; a diff for n4 taken after the n1
repairs restores those rows and leaves the n1 rows in place.

If you have multiple tables, you can script the diff step. The following
example loops through a list of table names (customize the list to
match your schema); each list in `NODE_LISTS` must include the survivor
that you chose in Phase 1, and together the lists must cover every
survivor. With n3 as the source, use `n2,n3,n4 n2,n3,n5`; with n5 as the
source, use `n2,n3,n5 n2,n4,n5`:

```bash
FAILURE_UNTIL="2026-02-11T14:30:00Z"
CLUSTER="mycluster"
NODE_LISTS="n2,n3,n4 n2,n3,n5"
FAILED=""

for table in customers orders products invoices; do
  for nodes in $NODE_LISTS; do
    echo "Checking table: public.$table on $nodes"
    ./ace table-diff \
      --nodes "$nodes" \
      --against-origin n1 \
      --until "$FAILURE_UNTIL" \
      --output json \
      "$CLUSTER" public."$table" || FAILED="$FAILED $table($nodes)"
    # Wait so that the next diff file of this table gets a new name
    sleep 1
  done
done

if [ -n "$FAILED" ]; then
  echo "table-diff failed for:$FAILED"
fi
```

The loop runs every diff and then lists each run that failed; fix the cause
and run those diffs again. `table-diff` exits with status 0 when it finds
differences, so the exit status shows only errors. Check the output of each
run for `TABLES DO NOT MATCH`; the `Diff report written to` line that follows
names the diff file for that table and node list. In a multiple-node failure,
run the loop for n1 now; in Phase 3, after every n1 repair, run it again with
n4 in `--against-origin` and a time at or after n4's failure in
`FAILURE_UNTIL`.

---

## Phase 3: Repair All Affected Tables

For *each* table that had differences in Phase 2, run ACE `table-repair`
using the diff file that was produced. You must run repair in recovery
mode and include `--preserve-origin` so that repaired rows keep their
original `origin ID` and `commit timestamp`. Without
`--preserve-origin`, repaired rows would get n2's origin ID and a new
commit time, which can cause replication conflicts and incorrect ordering.
With `--preserve-origin`, ACE writes each repaired row with the commit
timestamp it had on the source of truth and a replication origin named
`node_n1`, so n2's commit timestamps stay correct.

Choose one node as the source of truth for repair. In our scenario, n3 (and
n4 and n5) have the complete data, so we chose n3. Always set
`--source-of-truth` to the survivor that you chose in Phase 1. ACE's
automatic selection reads only the origin and slot LSNs, so it can pick a
survivor that Phase 1 ruled out, such as one still in its initial copy.

### Repair Command for Each Table

For each table that had differences, run the following command, replacing
the diff filename and table name with the ones from your `table-diff` run:

```bash
./ace table-repair \
  --diff-file=public_customers_diffs-20260211143000.json \
  --nodes n2,n3,n4 \
  --recovery-mode \
  --source-of-truth n3 \
  --preserve-origin \
  mycluster public.customers
```

- `--diff-file` – The JSON file produced by table-diff for this table.
- `--nodes n2,n3,n4` – The nodes from the diff run (n2 will be repaired;
  n3 is the source of truth). ACE repairs only the rows in the diff file;
  if the other diff from Phase 2 shows differences, repair with that file
  and its `--nodes` list too.
- `--recovery-mode` – Required when the diff was created with
  `--against-origin`; tells ACE this is a catastrophic-failure recovery.
- `--source-of-truth n3` – Use n3's copy of the data to repair n2. Always
  set this to the survivor that you chose in Phase 1.
- `--preserve-origin` – Preserves the commit timestamp of each repaired row
  (to microsecond precision). ACE writes the repaired rows with a
  replication origin named `node_n1` that it creates on n2; that origin
  isn't Spock's node ID for n1, so an `--against-origin n1` diff run after
  the repair still lists the repaired rows, or fails with
  `table filter produced no rows`. Validate with the full-table diff in
  Phase 4.

Repeat for every table that had differences, for example:

```bash
./ace table-repair \
  --diff-file=public_orders_diffs-20260211143000.json \
  --nodes n2,n3,n4 \
  --recovery-mode \
  --source-of-truth n3 \
  --preserve-origin \
  mycluster public.orders

./ace table-repair \
  --diff-file=public_products_diffs-20260211143000.json \
  --nodes n2,n3,n4 \
  --recovery-mode \
  --source-of-truth n3 \
  --preserve-origin \
  mycluster public.products
```

**Multiple node failure (e.g. n1 and n4 both failed):** Repair in two
rounds, using the **same** source of truth (n3) and `--preserve-origin`
every time. First, repair every table with the files from your n1 diffs.
Then run the n4 diffs from Phase 2 for every table, and repair with the new
files. Don't run the n4 diffs before the n1 repairs are complete; a repair
works only from its diff file, so a repair from an earlier n4 diff can
delete rows that the n1 repair restored. Example for one table:

```bash
# Round 1: repair n2 for rows from n1
./ace table-repair \
  --diff-file=public_customers_diffs-20260211144000.json \
  --nodes n2,n3,n5 --recovery-mode --source-of-truth n3 \
  --preserve-origin mycluster public.customers

# Round 2, after every table's n1 repair: diff for n4, then repair
./ace table-diff --nodes n2,n3,n5 --against-origin n4 \
  --until 2026-02-11T14:40:00Z --output json mycluster public.customers

./ace table-repair \
  --diff-file=public_customers_diffs-20260211145000.json \
  --nodes n2,n3,n5 --recovery-mode --source-of-truth n3 \
  --preserve-origin mycluster public.customers
```

In both rounds the source of truth is n3, and the commit timestamp is
preserved for every repaired row. ACE marks the rows from n4 with a local
replication origin named `node_n4`. The n1 repair can delete rows that n4
updated last; the n4 repair restores them. If the n1 diff for a table
reports `table filter produced no rows`, see
[Troubleshooting](#table-diff-reports-table-filter-produced-no-rows).

!!! warning
    
    Always use `--preserve-origin` when repairing after a catastrophic node
    failure. This option ensures that the **origin ID** and **commit
    timestamp** are preserved for every repaired row. If you omit it,
    repaired rows will have n2's origin ID and a new timestamp, which can
    cause replication conflicts and incorrect conflict resolution.

For more details on recovery mode and how origin ID and timestamp
preservation works, see the [ACE repository](https://github.com/pgEdge/ace)
and the ACE docs: [Using ACE for CNF
recovery](https://github.com/pgEdge/ace/blob/main/docs/using-ace-for-cnf-recovery.md)
and the [table-repair command
reference](https://github.com/pgEdge/ace/blob/main/docs/commands/repair/table-repair.md).

---

## Phase 4: Validate That All Tables Match

After repairing every affected table, verify that n2 now matches n3, n4, and
n5. Re-run `table-diff` for every table in your list, including tables that
needed no repair, **without** `--against-origin` and `--until`. That compares
the full table content across the survivors:

```bash
CLUSTER="mycluster"
NODE_LISTS="n2,n3,n4 n2,n3,n5"
FAILED=""

for table in customers orders products invoices; do
  for nodes in $NODE_LISTS; do
    echo "Validating table: public.$table on $nodes"
    ./ace table-diff --nodes "$nodes" --output json \
      "$CLUSTER" public."$table" || FAILED="$FAILED $table($nodes)"
    sleep 1
  done
done

if [ -n "$FAILED" ]; then
  echo "table-diff failed for:$FAILED"
fi
```

`table-diff` compares at most three nodes in one run, so the loop runs each
table with two node lists. Use the same lists as in Phase 2, so that each
diff includes the survivor that you chose in Phase 1; with n5 as the source,
use `n2,n3,n5 n2,n4,n5`. As in Phase 2, check the output of each run for
`TABLES DO NOT MATCH` and for runs that failed.

If ACE reports that the tables match, n2 has been successfully recovered.
At this point, continue to [Phase 5: Spock Cleanup](#phase-5-spock-cleanup)
to remove the failed node, and then allow application traffic to flow
again. If writes were occurring on other nodes
during the repair, a final table-diff run (without `--against-origin` or
`--until`) will confirm that n2 has caught up completely.

If any table still shows differences, review the diff report and consider
re-running repair for that table or checking for ongoing writes during the
diff. The `--against-origin` diff doesn't include rows that n1 deleted but
another node wrote. To repair them, pause application writes, wait until the
in-flight transactions finish and commit or roll back each prepared transaction
on every survivor (use the `pg_stat_activity` and `pg_prepared_xacts` queries
in step 5 of [Adding a Node with pgBackRest](../modify/add_node_pgbackrest.md)),
confirm that the survivor
you chose in Phase 1 has applied every other survivor's writes (run
`spock.sync_event()` on each other survivor and wait for each LSN with
`spock.wait_for_sync_event()` on the chosen survivor), check
`spock.exception_log` on the chosen survivor for discarded transactions from
any survivor and reconcile those rows by hand, run the full-table diff again
with the chosen survivor in `--nodes`, and repair with that file using
`--source-of-truth` set to the chosen survivor and `--preserve-origin`, without
`--recovery-mode`. For example, if you chose n3 in Phase 1, run
`./ace table-repair --diff-file=<file> --nodes n2,n3,n4 --source-of-truth
n3 --preserve-origin mycluster public.products`. Set `--nodes` to the same list
as the diff file. ACE repairs only the nodes you list, so that list must
include both the chosen survivor and every node where the diff found a
difference; if it doesn't, run the diff again with a list that does. For
example, if you chose n5 and the `n2,n3,n4` diff found a difference on n4, run
the diff again with `--nodes n2,n4,n5` and repair with that file,
`--nodes n2,n4,n5`, and `--source-of-truth n5`. `table-diff` accepts at most
three nodes, so if the differences are on more than two survivors and the
chosen survivor isn't among them, run separate diffs that each include the
chosen survivor, and repair with each diff file and its own `--nodes` list.
For example, if you chose n5 and the `n2,n3,n4` diff found differences on all
three nodes, run the diff with `--nodes n2,n3,n5` and with `--nodes n4,n5`,
and repair with each file and its list.
Pausing writes and catching up first matters, because a standard repair deletes
rows from n2 that haven't reached the chosen survivor yet. See the
[Troubleshooting](#troubleshooting) section for common causes and remedies.

```mermaid
flowchart LR
  subgraph before [Before Recovery]
    N2_before[n2 missing data]
    N3_before[n3 complete]
    N4_before[n4 complete]
    N5_before[n5 complete]
  end

  subgraph after [After Recovery]
    N2_after[n2 repaired]
    N3_after[n3 complete]
    N4_after[n4 complete]
    N5_after[n5 complete]
  end

  before --> after
```

---

## Phase 5: Spock Cleanup

When every table matches, remove the failed node (in our case, n1) from the
cluster so that the remaining nodes no longer expect replication from or to
n1. Complete this phase only after the repair and validation phases, and only
when you're sure n1 won't come back in this recovery.

On each surviving node (n2, n3, n4, and n5), complete the following steps:

1. Drop every subscription on the node that receives changes from n1 with
   [`spock.sub_drop()`](../spock_functions/functions/spock_sub_drop.md).
   Because n1 is unreachable, Spock can't drop the subscription's
   replication slot on n1 and logs a warning; you can ignore the warning.
   For example, on n2 run the following command:

    ```sql
    SELECT spock.sub_drop('sub_n2_n1');
    ```

2. Remove n1 from the node's Spock catalog with
   [`spock.node_drop()`](../spock_functions/functions/spock_node_drop.md).
   `spock.node_drop()` changes only the catalog of the node you run it on,
   so you must run it on every surviving node. When the dropped
   subscription was the node's only reference to n1, `spock.sub_drop()`
   already removed n1's node record; the `ifexists` argument makes the call
   succeed in that case:

    ```sql
    SELECT spock.node_drop('n1', ifexists := true);
    ```

    The call returns `f` when `spock.sub_drop()` already removed n1's node
    record; that result is expected.

3. Drop the replication origin that ACE created on the node when it repaired
   rows from n1. ACE names the origin `node_` followed by the failed node's
   name, and creates it only on nodes it repaired. List the origin on the
   node; the query returns no rows on a node that ACE didn't repair:

    ```sql
    SELECT roident, roname FROM pg_replication_origin
     WHERE roname IN ('node_n1');
    ```

    Dropping the origin removes its name, so if you need to know later which
    node wrote the repaired rows, save this output first. Then drop the
    origin with the following command; the command drops only an origin
    that exists, so it doesn't fail on a node that ACE didn't repair:

    ```sql
    SELECT pg_replication_origin_drop(roname)
      FROM pg_replication_origin
     WHERE roname IN ('node_n1');
    ```

    In a multiple-node failure, name every failed node's origin in both
    commands, for example `IN ('node_n1', 'node_n4')`. Dropping the origin
    doesn't change the repaired rows or their commit timestamps. After you
    drop it, confirm that replication still works by writing a test row, as
    described in the
    [Post-Recovery Validation Checklist](#replication-status).

Each survivor also keeps the replication slot for n1's subscription from
that survivor, and the slot retains WAL until you drop it. The
[Post-Recovery Validation Checklist](#replication-slot-cleanup) shows how
to find and drop it.

!!! warning
    
    Dropping the node and subscriptions is irreversible; make sure you have
    identified the failed node correctly and that you do not need to bring n1
    back before doing this.

After cleanup, your cluster has four nodes: n2, n3, n4, and n5.

If **two or more** nodes failed (e.g. n1 and n4), you'll perform these steps
for each node; for example, drop both `node_n1` and `node_n4`.
    
---

## Why Preserve Origin ID and Timestamp?

The repairs that ACE writes to n2 originated on n1. Each row has an 
**origin ID** (that identifies which node wrote it) and a **commit timestamp** 
(that identifies when it was committed). Spock uses these for conflict 
resolution and to keep replication consistent.

If you repair **without** `--preserve-origin`, the repaired rows get n2's
origin ID and a new commit timestamp. That can cause:

- **Replication conflicts** – If n1 ever comes back or you add another node
  with n1's history, the cluster may see the same row with different origin
  IDs and timestamps and report conflicts.
- **Incorrect ordering** – Spock uses commit timestamps and origin ID for
  conflict resolution (for example, last-write-wins). Wrong timestamps or
  origin IDs can lead to wrong outcomes.
- **Lost data lineage** – You lose an accurate record of which node
  produced which data.

If you repair **with** `--preserve-origin`, ACE keeps the original commit
timestamp (to microsecond precision) for each repaired row and writes it
with a replication origin named `node_n1`, not with Spock's node ID for n1.
The repaired rows on n2 then keep the commit times they had on the source of
truth, so conflict resolution compares the same times as for the original
rows. When two writes have the same commit timestamp, Spock 5 breaks the tie
with the tiebreaker of the node that applies the change, not with the row's
origin, so the local origin doesn't change the outcome. Until you drop the
origin in [Phase 5](#phase-5-spock-cleanup), its name also shows which node
wrote the rows; the drop removes the name.

For catastrophic node failure recovery, always use `--preserve-origin` when
you run table-repair.

---

## Important Considerations when using ACE

Review the following considerations before performing a recovery with ACE.

### Multi-Table Recovery

When performing a recovery between nodes with multiple tables:

- **Check every table** – Run table-diff on all replicated tables, not just
  one. Only then will you see the full picture of what is missing on n2.
- **Prioritize if needed** – If you have many tables, you can repair
  critical tables first, then the rest. Just ensure you eventually run diff
  and repair for every affected table.
- **Same cutoff for all** – Use the same `--until` timestamp for every
  table so that you're consistently fencing at the same failure time.
- **Same source of truth** – Using one node (e.g., n3) as source of truth
  for all tables keeps the process simple. If you have a reason to use
  different sources per table, you can, but document it so you don't get
  confused later.

### Large Tables

For very large tables, ACE supports options such as `--table-filter` to
restrict the comparison to a subset of rows. This allows you to run diff
and repair in chunks. See the 
[ACE table-diff command documentation](https://github.com/pgEdge/ace/tree/main/docs/commands/diff)
for details.

### When to Specify --source-of-truth

Always specify `--source-of-truth` and set it to the survivor that you chose
in Phase 1 (in our example, n3). Don't omit it; ACE's automatic selection
reads only the origin and slot LSNs, so it can pick a survivor that Phase 1
ruled out.

### Catastrophic Failure vs. Network Partition

A catastrophic node failure means the node is gone (crashed,
unrecoverable). A network partition might mean the node is still running
but temporarily unreachable. If you're only dealing with a partition, you
might prefer to wait for connectivity to return or to fail over in a
planned way rather than dropping the node and doing ACE recovery. Use this
procedure when you've decided that the node is permanently lost for this
cluster.

---

## Troubleshooting

### ACE says LSN Information is Missing

Specify `--source-of-truth` explicitly (e.g. `--source-of-truth n3`) so ACE
doesn't need LSNs to choose a source of truth. With `--preserve-origin`, ACE
still reads n1's origin LSN from a survivor to preserve commit timestamps.
After the Phase 5 cleanup that LSN is gone, so ACE logs
`origin LSN not available` and
`falling back to regular repair (timestamps will be current)`; it still
writes the source's data, but every row it repairs gets the current commit
time instead of n1's. Run every repair for n1's rows, including the Phase 4
repairs, before Phase 5. If you must repair after the cleanup, expect current
commit timestamps on the repaired rows, and record which rows you repaired.

### More than One node is behind

Run `diff` and `repair` commands for all potentially lagging nodes in 
`--nodes`. The source of truth should be a node that has full data; repair
will fix the others.

### Auto source-of-truth selection fails or ties

Provide `--source-of-truth <node_name>` with the name of a node you know has
the complete data.

### Origin metadata missing for some rows

ACE may log a warning and repair those rows without preserving origin ID and
timestamp. Ensure that `track_commit_timestamp` is `on`, that you pass
`--preserve-origin` to `table-repair`, and that you repair before the Spock
cleanup in Phase 5; check the diff file and ACE logs.

### table-diff reports "table filter produced no rows"

ACE checks for matching rows only on the node in `--nodes` with the most rows
(by planner estimate), and returns this error when that node has no rows from
the failed node committed before the `--until` time. In a multiple-node
failure, this happens when the other failed node updated every row of the
table.

To see which case applies, run the following query on each survivor before any
repair; it counts the table's rows from n1 committed before the `--until` time:

```sql
SELECT count(*) FROM public.products
 WHERE (spock.xact_commit_timestamp_origin(xmin)).roident =
       (SELECT node_id FROM spock.node WHERE node_name = 'n1')
   AND (spock.xact_commit_timestamp_origin(xmin)).timestamp <= '<until>';
```

Rows replicated from n1 carry Spock's node ID for n1, not the local replication
origin ID.

If no node has such rows, skip the repair, but still validate the table in
Phase 4; n1 can have deleted rows that other nodes wrote. If n2 has none but
the other survivors do, run `table-diff` for that table with n2 and the
survivor that you chose in Phase 1 in `--nodes`, without `--against-origin`
and `--until`, and then run `table-repair` with that diff file, the same
`--nodes`, `--source-of-truth` set to the chosen survivor, and
`--preserve-origin`, without `--recovery-mode`. For example, with n5 as the
source, use `--nodes n2,n5` and `--source-of-truth n5`. Before that diff,
pause application writes, wait for in-flight transactions to finish, commit
or roll back prepared transactions, and confirm that the chosen survivor has
applied every survivor's writes, as described in Phase 4. Otherwise, the repair
can delete rows from n2 that haven't reached the chosen survivor yet, or
overwrite them with older values; `--upsert-only` skips the deletes but still
updates rows, so it doesn't replace the pause.

### Tables still differ after repair

Re-run `table-diff` without `--against-origin` to see the current state. If
writes occurred during repair, run diff again and repair if needed. For large
tables, consider performing a chunked repair with `--table-filter`.

### Source node fails mid-replay

If the node you chose as your source of truth (e.g., n3) fails or becomes
unavailable while ACE is still running repairs, stop the repair immediately
and switch to a different fully-synchronized survivor before continuing.

1. Confirm which remaining nodes still have complete data; run the
   replication origin query from [Phase 1](#phase-1-assess-the-damage) on
   each one for every failed node, and compare the positions for each
   replication set. Skip any survivor with an empty `remote_lsn` or a
   `sync_complete` value that isn't `t`.
2. Pick a new source of truth (e.g., n4 or n5) and re-run `table-repair`
   with `--source-of-truth n4` for any tables that were not yet fully
   repaired.

!!! warning

    If your cluster has only three nodes and the source-of-truth node also
    fails mid-replay, you may have no fully-synchronized survivor left. In
    that situation you cannot guarantee a complete, conflict-free repair and
    some data loss is possible. Minimize this risk by keeping at least one
    additional warm standby or by pausing application writes before starting
    the recovery.

### Recovery fails entirely (non-Spock failure)

If the recovery cannot be completed — for example, because the lagging node
itself has suffered hardware or OS failure during the repair process — you
may need to rebuild it from scratch rather than repair it in place. In that
case, remove the damaged node from the cluster and add a fresh replacement
using the ZODAN node-management procedures:

- **Remove the damaged node** – Use
  [`spock.node_drop()`](../spock_functions/functions/spock_node_drop.md)
  (and drop related subscriptions) on the surviving nodes to clean up the
  cluster registry.
- **Add a replacement node** – Use ZODAN's `add_node` procedure to bring a
  new node into the cluster. ZODAN handles slot creation, initial sync, and
  subscription wiring automatically. See the
  [ZODAN documentation](../modify/zodan/index.md) and the
  [ZODAN tutorial](../modify/zodan/zodan_tutorial.md) for step-by-step
  instructions.

---

## Post-Recovery Validation Checklist

After completing all repair steps, work through the following checklist
before returning the cluster to normal production traffic.

### Replication Status

- Run `SELECT * FROM spock.sub_show_status();` on every node and confirm
  that all subscriptions show `replicating`.
- Query `spock.lag_tracker` on every node and confirm that
  `replication_lag_bytes` is zero or near zero for every surviving origin.
  Don't use `replication_lag` for this check; it grows while an origin is
  idle. The view can also keep a row with a NULL `origin_name` for the
  failed node; ignore that row.
- A stalled subscription can also show zero lag, so write a test row on
  each node and confirm that it arrives on every other survivor.
- Confirm that no subscription on any node still refers to the failed node;
  the subscriptions dropped in Phase 5 are not re-created.
- Verify that the recovered node (n2) appears in `SELECT * FROM spock.node;`
  on all surviving nodes and that its DSN is correct.

### Replication Slot Cleanup

- Run `SELECT slot_name, active, restart_lsn FROM pg_replication_slots;`
  on each node and confirm there are no stale or inactive slots left over
  from the failed node or from the recovery process.
- If any orphaned slots remain (for example, a slot for n1 that was
  never dropped), remove them with
  `SELECT pg_drop_replication_slot('<slot_name>');` on the node that owns
  the slot.
- Run `SELECT roname FROM pg_replication_origin;` on each node and confirm
  that no `node_n1` origin (or `node_n4`, after a multiple-node failure)
  remains from the ACE repairs. Drop any that remain with
  `SELECT pg_replication_origin_drop('node_n1');`, and then write a test row
  again to confirm that replication still works.

### Data Integrity Check

- Re-run `table-diff` on all tables **without**
  `--against-origin` or `--until` to confirm the full table content
  matches across all nodes:

    ```bash
    ./ace table-diff --nodes n2,n3,n4 --output json \
      mycluster public.<table_name>
    sleep 1
    ./ace table-diff --nodes n2,n3,n5 --output json \
      mycluster public.<table_name>
    ```

- Confirm ACE reports no differences for every table.
- Spot-check row counts on the recovered node against a known-good
  survivor for critical tables:

    ```sql
    SELECT COUNT(*) FROM public.customers;
    ```

- Verify that the commit timestamps on repaired rows match the source of
  truth (use `pg_xact_commit_timestamp()` and
  `spock.xact_commit_timestamp_origin()`); origin IDs are local to each
  node, so the numbers differ.

### Final Sign-off

- Monitor replication lag for at least 15–30 minutes after re-enabling
  application traffic to confirm the recovered node is keeping up.
- Review PostgreSQL logs on the recovered node for any replication
  errors or warnings.
- Document the recovery: nodes affected, failure time used for
  `--until`, source of truth used, and any tables that required re-repair.

---

## Summary

In summary, the basic steps required to recover a lagging or damaged
node vary only based on how many nodes you need to repair or rebuild:

In the event of a single node failure, complete the following steps:

1. Assess the damage: identify which nodes are behind and determine when the
   failure occurred.
2. Identify missing data: run ACE table-diff on all replicated tables with
   `--against-origin node_name` and `--until <failure_time>`.
3. Repair affected tables: run ACE table-repair with the following command
   options:

    - `--recovery-mode`
    - `--source-of-truth n3`
    - `--preserve-origin` (critical for maintaining replication metadata)

4. Validate the recovery: run table-diff again to confirm that all tables
   match across the surviving nodes.
5. Clean up Spock: on every surviving node, drop the subscriptions from the
   failed node, remove the failed node from the node's catalog, and drop the
   `node_n1` replication origin that ACE created.

The process is similar for a multi-node failure, with these key
differences:

1. Assess the damage: identify which nodes are behind and when each failure
   occurred.
2. Identify missing data: run table-diff once for each failed origin, for
   each table, with a `--until` time at or after that node's failure:

    - `--against-origin n1`, and repair every table for n1
    - `--against-origin n4`, after the n1 repairs are complete

3. Repair affected tables: run table-repair for each diff file produced;
   use the same `--source-of-truth` (for example, n3) for all repairs, and
   always include `--preserve-origin`. Repair with the n4 files only after
   the n1 repairs.
4. Validate the recovery: run table-diff again to confirm that all tables
   match.
5. Clean up Spock: on every surviving node, drop the subscriptions from all
   failed nodes, remove all of the failed nodes from the node's catalog, and
   drop the `node_n1` and `node_n4` replication origins that ACE created.

### Critical Reminder

In both scenarios, always use `--preserve-origin` to ensure that origin ID
and commit timestamp are preserved for every repaired row. Check all
replicated tables to ensure the lagging node is fully recovered.


## See also

- [ACE (Active Consistency Engine) on
  GitHub](https://github.com/pgEdge/ace) — build, install, and configure
  ACE; command reference and architecture docs are in the repository.
- [ACE documentation](https://github.com/pgEdge/ace/tree/main/docs) —
  configuration, CNF recovery, and command reference (e.g. `table-diff`,
  `table-repair`).
