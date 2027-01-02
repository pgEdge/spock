# Spock TAP test suite

End-to-end tests of spock as it runs: real PostgreSQL servers, real
subscriptions, worker restarts, crashes, standbys and upgrades.  Everything a
single session can prove lives in the pg_regress suite under
`tests/regress/`; this suite covers what needs more than one node or more
than one process.

## Layout

```
tests/tap/
  t/SpockTest.pm        the harness: everything reusable lives here
  t/NNN_<area>_<feature>.pl
  gen-schedules         builds the schedule files from each test's tier header
  schedule-pr           generated: tier pr
  schedule-daily        generated: tiers pr + daily
  schedule-weekly       generated: every test
  run_tests.sh          stand-alone runner used by some CI jobs
```

One file tests one feature.  The name says which: the number orders the file
within its area from simple to complex, the area is one word, and the feature
is a short noun phrase.

| numbers | area       | what it covers                                              |
|---------|------------|-------------------------------------------------------------|
| 001-049 | core       | extension, basic replication, GUCs, monitoring, progress    |
| 050-099 | ddl        | DDL replication, reserved objects, large objects            |
| 100-199 | node, sub, repset | node, subscription and replication set management    |
| 200-299 | sync       | initial copy, resync, sync events, sequences, pause         |
| 300-399 | apply      | the apply worker: delay, delta apply, spill, retries, crash recovery |
| 400-499 | conflict   | conflict detection and resolution                           |
| 500-599 | exception  | exception handling modes and the exception log              |
| 600-699 | slot, standby | failover slots, physical standbys, synchronous subscribers |
| 700-799 | zodan      | add_node / remove_node                                      |
| 800-899 | upgrade    | extension and rolling upgrades                              |

Inside a file the assertions run from the simplest check of the feature,
through its ordinary behaviour, to failure, restart and race cases, so the
first failing check tells you how much of the feature still works.

## Tiers

Every test carries a header line `# tier: pr`, `# tier: daily` or
`# tier: weekly`, and `gen-schedules` turns those into the schedule files.
The tiers are cumulative.

| tier   | runs                                   | budget                         |
|--------|----------------------------------------|--------------------------------|
| pr     | every pull request and push to main (`tap-pr.yml`) | under 30 minutes per major with `prove -j4` |
| daily  | once a day on main and open PRs (`tap-daily.yml`)  | a few hours                    |
| weekly | once a week on main (`tap-weekly.yml`) | anything, including network, old builds, clock changes |

Rules of thumb: a feature test under about 90 seconds is `pr`; slower
tests, stress and race reproductions and regression guards for specific past
bugs are `daily`; tests that need the network, another spock version, root,
or a changed system clock are `weekly`.  After changing a header run
`tests/tap/gen-schedules` and commit the schedule files; CI fails when they
are stale (`make check_schedules`).

## Running

Requirements: a PostgreSQL install with spock built and installed into it
(`make install`), its `bin` on `PATH`, and Perl with `IPC::Run` and
`Test::More` (both ship with a PostgreSQL build configured with
`--enable-tap-tests`).

```sh
make check_prove                       # pr tier, sequential
make check_prove PROVE_FLAGS=-j4       # pr tier, four files at a time
make check_prove_daily                 # pr + daily
make check_prove_weekly                # everything
make check_prove PROVE_TESTS='t/110_sub_create.pl t/200_sync_event.pl'

cd tests/tap && prove -I t t/110_sub_create.pl      # one file by hand
```

Every test owns a block of twenty ports starting at `10000 + N * 20`, where
`N` is the number in its file name, and a directory `/tmp/spock_tap/<test>/`.
Nothing is shared between tests, so `prove -j` is safe and a crashed test
never breaks the next one.  Environment variables:

| variable               | effect                                                     |
|------------------------|------------------------------------------------------------|
| `TESTLOGDIR`           | where logs go (default `logs/` under `tests/tap`)          |
| `SPOCK_TEST_PORT_BASE` | moves the port range (default 10000)                       |
| `SPOCK_TEST_TMPDIR`    | moves the data directories (default `/tmp/spock_tap`)      |
| `SPOCK_TEST_KEEP`      | keep the data directories after the test for inspection    |

Logs per test in `TESTLOGDIR`: `<test>.log` (every psql call with its exit
code, output and errors, plus every command run), `<test>_n1.log`,
`<test>_n2.log`, ... (the servers' own logs at `log_min_messages = debug1`),
and `<test>_<standby>.log` for standbys.

Some tests need the server built with injection points, the `lolor`
extension, a second PostgreSQL major, or network access to build an older
spock; each of those skips with its reason when the prerequisite is missing.

## Writing a test

Start from the header and shape every file follows:

```perl
#!/usr/bin/env perl
#
# 110_sub_create.pl - creating a subscription and what it sets up
#
# tier: pr
#
# What the feature is, what the test drives, what it asserts.  Name the
# issue the test guards when it guards one.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(create_cluster destroy_cluster psql_or_bail scalar_query
                 wait_for_table_count);

create_cluster(2, 'two-node cluster');
psql_or_bail(1, "CREATE TABLE t (id int primary key)");
...
destroy_cluster('teardown');
done_testing();
```

- Import only what the file uses, by name.
- Nodes are 1-based: `n1` is node 1.  Never compute a port or a path; ask
  the harness (`node_port`, `node_datadir`, `scratch_dir`, `standby_port`).
- Never `sleep` to let replication catch up: use `sync_nodes`,
  `poll_query_until`, `wait_for_row`, `wait_for_table_count` or
  `wait_for_log`.  A `sleep` that waits for the absence of an event carries
  a comment saying so.
- Every `ok()` label states the behaviour it checks, in the vocabulary of
  the file name.
- A reusable helper goes into `SpockTest.pm`, in the section it belongs to,
  exported and documented above its definition.
- Finish with `done_testing()`.

## The harness, by section

Read `t/SpockTest.pm` for the full documentation of each helper; this is
the map.

| section          | helpers                                                                 |
|------------------|-------------------------------------------------------------------------|
| environment      | `test_name`, `test_tier`, `get_test_config`, `pg_bin`, `pg_major`, `scratch_dir`, `repo_root` |
| cluster          | `create_cluster`, `cross_wire`, `cross_wire_first_two`, `destroy_cluster` |
| node lifecycle   | `node_port`, `node_datadir`, `node_conninfo`, `node_name`, `start_node`, `stop_node`, `restart_node`, `kill_node`, `reload_node`, `wait_for_pg_ready` |
| physical standby | `create_standby`, `start_standby`, `stop_standby`, `promote_standby`, `standby_port`, `standby_datadir`, `standby_walreceiver_pid`, `wait_for_standby_catchup` |
| configuration    | `set_guc`, `reset_guc`, `append_conf`, `output_plugin_libraries_conf`   |
| running SQL      | `psql`, `psql_or_bail`, `psql_ok`, `psql_fails`, `scalar_query`, `query_rows`, `run_on_node`, `psql_port`, `psql_port_or_bail`, `psql_background`, `psql_background_wait`, `psql_session` |
| spock objects    | `sub_create`, `sub_drop`, `sub_wait`, `repset_add_table`, `sub_skip_failed_xact` |
| waiting          | `wait_for_sub_status`, `wait_for_exception_log`, `poll_query_until`, `sync_nodes`, `wait_for_row`, `wait_for_table_count` |
| server logs      | `node_logfile`, `log_offset`, `log_since`, `wait_for_log`, `log_matches` |
| workers          | `apply_worker_pid`, `wait_for_apply_worker_restart`, `walsender_pid`, `restart_apply_worker` |
| zodan            | `zodan_load`, `zodan_add_node`, `zodan_remove_node`                     |
| other builds     | `spock_build_tree`, `start_node(..., bin => $dir)`                      |
| shell            | `system_or_bail`, `system_maybe`, `command_ok`                           |
| extras           | `ensure_lolor`, `injection_points_available`                             |

Node arguments accept a standby name wherever they accept a node number, so
`psql('sb1', ...)` and `wait_for_log('sb1', ...)` work on standbys.
