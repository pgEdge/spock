#!/usr/bin/env perl
#
# 308_apply_idle_timeout_restart_delay.pl - spock.apply_idle_timeout and spock.restart_delay_default
#
# tier: pr
#
# spock.apply_idle_timeout is the apply worker's safety net against a
# walsender that is alive but hung: TCP keepalives still succeed, so the
# worker counts the seconds since the last message it received and, past
# the timeout, raises a connection failure and exits so that it reconnects.
# The timer resets on every received message.  spock.restart_delay_default
# is how long the manager waits before it starts the worker again after
# such an exit.  The test runs with a 3 s idle timeout and a 7 s restart
# delay, shows that a provider sending data keeps the worker up, stops the
# walsender with SIGSTOP to simulate a hung provider, and asserts the
# timeout fires, is counted, is treated as a connection failure (no
# exception, subscription stays enabled), that the worker restarts only
# after restart_delay_default, and that replication resumes once the
# walsender is released.

use strict;
use warnings;
use lib 't';
use Test::More;
use SpockTest qw(
    create_cluster destroy_cluster
    psql_or_bail scalar_query sub_create sync_nodes
    wait_for_sub_status wait_for_row poll_query_until
    log_offset log_since wait_for_log
    apply_worker_pid walsender_pid
);

my $IDLE_S     = 3;
my $RESTART_MS = 7000;   # above the 5 s default, so the GUC value is what shows

create_cluster(2, 'provider and subscriber cluster',
               extra_conf => "spock.apply_idle_timeout = $IDLE_S\n" .
                             "spock.restart_delay_default = $RESTART_MS");

note('GUC values');

is(scalar_query(2, "SHOW spock.apply_idle_timeout"), "${IDLE_S}s", 'spock.apply_idle_timeout is 3 s');
is(scalar_query(2, "SHOW spock.restart_delay_default"), '7s', 'spock.restart_delay_default is 7 s');

psql_or_bail($_, "CREATE TABLE idle (id serial PRIMARY KEY, val text)") for 1, 2;
sub_create(2, 'sub_idle', 1, repsets => ['default'], sync_structure => 0, sync_data => 0);
my $stats = "FROM spock.subscription_stats WHERE subscription_name = 'sub_idle'";

note('a provider that keeps sending resets the timer');

# Commit a row every second for twice the idle timeout: the timer is
# reset by each message, so the worker must never time out.
my $pid = apply_worker_pid(2, 'sub_idle');
psql_or_bail(1, q{
    CREATE PROCEDURE idle_feed(n int) LANGUAGE plpgsql AS $$
    BEGIN
        FOR i IN 1..n LOOP
            INSERT INTO idle (val) VALUES ('feed ' || i);
            COMMIT;
            PERFORM pg_sleep(1);
        END LOOP;
    END $$;
});
psql_or_bail(1, "CALL idle_feed(" . (2 * $IDLE_S) . ")");
ok(sync_nodes(1, 2), 'the fed rows are applied');
is(apply_worker_pid(2, 'sub_idle'), $pid, 'the apply worker stayed up while data kept arriving');
is(scalar_query(2, "SELECT idle_timeouts $stats"), '0', 'no idle timeout was counted');

note('a hung walsender trips the idle timeout');

my $slot = scalar_query(2, "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_idle'");
my $ws = walsender_pid(1, $slot);
like($ws, qr/^\d+$/, 'found the walsender serving the subscription');

my $off = log_offset(2);
ok(kill('STOP', $ws), 'walsender stopped with SIGSTOP');
ok(wait_for_log(2, qr/no data received for $IDLE_S seconds, reconnecting \(spock\.apply_idle_timeout\)/,
                $off, 3 * $IDLE_S + 10),
   'the apply worker reports the idle timeout');
ok(wait_for_log(2, qr/connection error during apply, exiting via rethrow/, $off, 10),
   'the idle timeout is handled as a connection error');
ok(poll_query_until(2, "SELECT idle_timeouts = 1 $stats"), 'the idle timeout is counted once');
is(scalar_query(2, "SELECT count(*) FROM spock.exception_log"), '0',
   'the idle timeout is not an exception');
is(scalar_query(2, "SELECT sub_enabled FROM spock.subscription WHERE sub_name = 'sub_idle'"), 't',
   'the subscription stays enabled');

note('the worker restarts after restart_delay_default');

# The walsender is released at once, so what paces the restart is only
# the delay the manager applies after the worker's exit.
ok(kill('CONT', $ws), 'walsender released with SIGCONT');
my $new_pid = apply_worker_pid(2, 'sub_idle', 60);
like($new_pid, qr/^\d+$/, 'a new apply worker is started');
isnt($new_pid, $pid, 'the new worker is a different process');

# Timestamps come from the log line prefix (%m): the error that ended the
# old worker and the start of the new one.
sub log_time_of {
    my ($re) = @_;
    for my $l (split /\n/, log_since(2, $off)) {
        next unless $l =~ $re;
        my ($h, $m, $s) = $l =~ /^\S+ (\d\d):(\d\d):(\d\d\.\d+)/ or next;
        return $h * 3600 + $m * 60 + $s;
    }
    return undef;
}
my $t_error = log_time_of(qr/no data received for $IDLE_S seconds/);
my $t_start = log_time_of(qr/\[$new_pid\].*starting apply worker/);
ok(defined $t_error && defined $t_start, 'both the exit and the restart are in the log');
my $gap = ($t_start // 0) - ($t_error // 0);
$gap += 86400 if $gap < 0;    # midnight between the two lines
cmp_ok($gap, '>=', $RESTART_MS / 1000,
       sprintf('the restart waited restart_delay_default (%.1f s)', $gap));
cmp_ok($gap, '<', 30, 'the restart did not wait much longer than restart_delay_default');

note('replication resumes');

ok(wait_for_sub_status(2, 'sub_idle', 'replicating', 60), 'the subscription is replicating again');
psql_or_bail(1, "INSERT INTO idle (val) VALUES ('after idle timeout')");
ok(wait_for_row(2, 'idle', "val = 'after idle timeout'", 60), 'a new row replicates after the restart');
is(scalar_query(2, "SELECT count(*) FROM idle"), scalar_query(1, "SELECT count(*) FROM idle"),
   'no row was lost or duplicated across the restart');
is(scalar_query(2, "SELECT idle_timeouts $stats"), '1', 'no further idle timeout after the restart');

destroy_cluster('teardown');
done_testing();
