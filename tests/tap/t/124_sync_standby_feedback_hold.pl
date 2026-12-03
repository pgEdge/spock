use strict;
use warnings;
use Test::More;
use lib '.';
use lib 't';
use SpockTest qw(
    create_cluster destroy_cluster
    get_test_config system_or_bail command_ok system_maybe
    psql_or_bail scalar_query apply_worker_pid
);
use Time::HiRes qw(time sleep);
use File::Temp qw(tempdir);
use IO::Socket::INET;

# =============================================================================
# Test: 124_sync_standby_feedback_hold.pl
#
# Regression test for the apply worker reporting flush/apply feedback beyond
# what its synchronous physical standby has flushed (GitHub issue #636).
#
# Topology: n1 (publisher) --logical--> n2 (subscriber) --physical--> standby
#
# While the standby's walreceiver is frozen (SIGSTOP), a change committed on
# n1 is applied on n2 but cannot be confirmed by the standby.  The publisher's
# slot confirmed_flush_lsn must therefore NOT advance past that change.  Once
# the standby resumes, the slot must catch up.
# =============================================================================

# --------------------------------------------------------------------------
# Helper: query on an arbitrary port
# --------------------------------------------------------------------------
sub qport {
    my ($pg_bin, $host, $port, $dbname, $user, $sql) = @_;
    my $out = `$pg_bin/psql -X -h $host -p $port -d $dbname -U $user -t -c "$sql" 2>/dev/null`;
    $out //= '';
    $out =~ s/^\s+|\s+$//g;
    return $out;
}

# --------------------------------------------------------------------------
# Helper: a TCP port nobody listens on right now
# --------------------------------------------------------------------------
sub free_port {
    my $sock = IO::Socket::INET->new(Listen => 1, LocalAddr => '127.0.0.1',
                                     LocalPort => 0, Proto => 'tcp')
        or die "cannot find a free port: $!";
    my $port = $sock->sockport;
    close($sock);
    return $port;
}

# --------------------------------------------------------------------------
# Helper: poll until condition or timeout
# --------------------------------------------------------------------------
sub wait_until {
    my ($timeout, $poll, $cond) = @_;
    my $deadline = time() + $timeout;
    while (time() < $deadline) {
        return 1 if $cond->();
        sleep($poll);
    }
    return 0;
}

# --------------------------------------------------------------------------
# Helper: wait until the publisher has received $n further feedback messages
# from the subscriber's apply worker, so that a slot which stays put has been
# offered several chances to advance.
# --------------------------------------------------------------------------
sub wait_feedback_cycles {
    my ($n) = @_;
    my $last = scalar_query(1, "SELECT max(reply_time) FROM pg_stat_replication");
    my $seen = 0;
    my $ok = wait_until(60, 0.5, sub {
        my $t = scalar_query(1, "SELECT max(reply_time) FROM pg_stat_replication");
        if ($t ne $last) { $last = $t; $seen++; }
        return $seen >= $n;
    });
    return $ok;
}

# ==========================================================================
# 1. Create 2-node Spock cluster
# ==========================================================================
create_cluster(2, 'Create 2-node Spock cluster');

my $config         = get_test_config();
my $host           = $config->{host};
my $dbname         = $config->{db_name};
my $db_user        = $config->{db_user};
my $db_password    = $config->{db_password};
our $pg_bin         = $config->{pg_bin};
my $node_ports     = $config->{node_ports};
my $node_dirs      = $config->{node_datadirs};
my $publisher_port = $node_ports->[0];     # n1
my $subscriber_port = $node_ports->[1];    # n2
my $subscriber_dir = $node_dirs->[1];

# Short keepalive interval on the publisher (the walsender asks for a reply
# every wal_sender_timeout / 2) so that feedback cycles pass quickly.
psql_or_bail(1, "ALTER SYSTEM SET wal_sender_timeout = '4s'");
psql_or_bail(1, "SELECT pg_reload_conf()");

# ==========================================================================
# 2. Create subscription n2 -> n1
# ==========================================================================
psql_or_bail(2, "SELECT spock.sub_create(
    'sub_n2_n1',
    'host=$host dbname=$dbname port=$publisher_port user=$db_user password=$db_password',
    ARRAY['default','default_insert_only','ddl_sql'],
    true, true
)");

my $sub_active = wait_until(60, 3, sub {
    my $s = scalar_query(2,
        "SELECT sub_enabled FROM spock.subscription WHERE sub_name = 'sub_n2_n1'");
    $s =~ s/\s+//g;
    return $s eq 't';
});
ok($sub_active, 'Subscription sub_n2_n1 active on n2');

# ==========================================================================
# 3. Create a physical replication slot on n2 for the sync standby
# ==========================================================================
psql_or_bail(2,
    "SELECT pg_create_physical_replication_slot('n2_hold_slot')");
pass('Physical replication slot created on n2 for sync standby');

# ==========================================================================
# 4. Build a physical standby of n2 via pg_basebackup
# ==========================================================================
my $standby_port    = free_port();
our $standby_datadir = tempdir('spock_sync_hold_standby_XXXXXX', TMPDIR => 1, CLEANUP => 0);
my $standby_logdir  = "$standby_datadir/pg_log";

# Stop the extra standby even if the test dies early: the cluster teardown only
# knows about the registered nodes.
END {
    if (defined $standby_datadir && -d $standby_datadir) {
        # The subscriber must not wait for the standby that is about to go
        # away, or the cluster teardown (sub_drop) would hang.
        if (defined $subscriber_port) {
            system_maybe("$pg_bin/psql", '-h', $host, '-p', $subscriber_port,
                '-d', $dbname, '-U', $db_user,
                '-c', "ALTER SYSTEM RESET synchronous_standby_names");
            system_maybe("$pg_bin/psql", '-h', $host, '-p', $subscriber_port,
                '-d', $dbname, '-U', $db_user,
                '-c', "SELECT pg_reload_conf()");
        }
        system("$pg_bin/pg_ctl stop -D $standby_datadir -m immediate >/dev/null 2>&1");
        system("rm -rf $standby_datadir 2>/dev/null");
    }
}

system_or_bail("$pg_bin/pg_basebackup",
    '-D', $standby_datadir,
    '-h', $host, '-p', $subscriber_port, '-U', $db_user,
    '-X', 'stream', '-R');
pass('Physical standby of n2 created via pg_basebackup');

# ==========================================================================
# 5. Configure standby
# ==========================================================================
system_or_bail('mkdir', '-p', $standby_logdir);
{
    open(my $conf, '>>', "$standby_datadir/postgresql.conf")
        or die "Cannot open standby postgresql.conf: $!";
    print $conf "\n# ---- sync standby overrides ----\n";
    print $conf "port                 = $standby_port\n";
    print $conf "hot_standby          = on\n";
    print $conf "hot_standby_feedback = on\n";
    print $conf "primary_slot_name    = 'n2_hold_slot'\n";
    print $conf "log_directory        = '$standby_logdir'\n";
    print $conf "log_filename         = 'standby.log'\n";
    close($conf);
}

system_or_bail("$pg_bin/pg_ctl", 'start',
    '-D', $standby_datadir, '-l', "$standby_datadir/startup.log", '-w');
command_ok(["$pg_bin/pg_isready", '-h', $host, '-p', $standby_port],
    'Sync standby is accepting connections');

my $in_recovery = qport($pg_bin, $host, $standby_port,
    $dbname, $db_user, "SELECT pg_is_in_recovery()");
is($in_recovery, 't', 'Sync standby is in recovery (streaming from n2)');

# ==========================================================================
# 6. Configure n2 with synchronous_standby_names pointing at the standby
# ==========================================================================
# Wait for the standby walreceiver to register so synchronous_standby_names
# actually has someone to wait on (otherwise commits block forever).
my $standby_registered = wait_until(30, 2, sub {
    my $c = scalar_query(2,
        "SELECT count(*) FROM pg_stat_replication WHERE application_name = 'walreceiver'");
    $c =~ s/\s+//g;
    return $c > 0;
});
ok($standby_registered, 'n2_standby walreceiver is registered on n2');

psql_or_bail(2, "ALTER SYSTEM SET synchronous_standby_names = 'walreceiver'");
# synchronous_commit = 'on' is the default and already means "wait for the
# named standbys to flush"; we only need to set it explicitly if the cluster
# config has overridden it.
psql_or_bail(2, "ALTER SYSTEM SET synchronous_commit = 'on'");
psql_or_bail(2, "SELECT pg_reload_conf()");
sleep(2);

my $ssn = scalar_query(2, "SHOW synchronous_standby_names");
$ssn =~ s/\s+//g;
is($ssn, 'walreceiver',
    'n2 synchronous_standby_names = walreceiver');

# ==========================================================================
# 7. Baseline: with a healthy standby the slot advances past a new row
# ==========================================================================
psql_or_bail(1, "CREATE TABLE hold_test (id int PRIMARY KEY, v text)");
sleep(3);
psql_or_bail(1, "INSERT INTO hold_test VALUES (1, 'baseline')");
my $base_lsn = scalar_query(1, "SELECT pg_current_wal_lsn()");
$base_lsn =~ s/\s+//g;

my $slot_where = "slot_type = 'logical' AND slot_name LIKE 'spk_${dbname}_n1_%'";

my $caught_up = wait_until(60, 1, sub {
    my $r = scalar_query(1,
        "SELECT bool_and(confirmed_flush_lsn >= '$base_lsn'::pg_lsn) "
      . "FROM pg_replication_slots WHERE $slot_where");
    $r =~ s/\s+//g;
    return $r eq 't';
});
ok($caught_up, 'baseline: publisher slot advances while standby is healthy');

# ==========================================================================
# 8. Freeze the standby's walreceiver so it cannot flush anything
# ==========================================================================
our $wr_pid = qport($pg_bin, $host, $standby_port, $dbname, $db_user,
    "SELECT pid FROM pg_stat_wal_receiver");
$wr_pid =~ s/\s+//g;
ok($wr_pid =~ /^\d+$/, "found standby walreceiver pid ($wr_pid)");
# Never leave the walreceiver stopped if the test dies early.
my $wr_stopped = 1;
END { kill('CONT', $wr_pid) if $wr_stopped && defined $wr_pid && $wr_pid =~ /^\d+$/; }
kill('STOP', $wr_pid);

psql_or_bail(1, "INSERT INTO hold_test VALUES (2, 'held')");

# Row is applied locally on n2 (apply worker does not wait on the standby)
my $applied = wait_until(30, 1, sub {
    my $v = scalar_query(2, "SELECT v FROM hold_test WHERE id = 2");
    $v =~ s/\s+//g;
    return $v eq 'held';
});
ok($applied, 'held row applied locally on n2');

# The held transaction's end position on n1 is what the subscriber's origin
# recorded when it applied the commit.
my $held_lsn = scalar_query(2,
    "SELECT max(remote_lsn) FROM pg_replication_origin_status "
  . "WHERE external_id <> ''");
$held_lsn =~ s/\s+//g;
ok($held_lsn =~ m{^[0-9A-F]+/[0-9A-F]+$}, "held transaction end LSN is $held_lsn");

ok(wait_feedback_cycles(3), 'publisher received feedback while the commit is held');

my $advanced = scalar_query(1,
    "SELECT bool_or(confirmed_flush_lsn >= '$held_lsn'::pg_lsn) "
  . "FROM pg_replication_slots WHERE $slot_where");
$advanced =~ s/\s+//g;
is($advanced, 'f',
    'publisher slot did NOT advance past a change the sync standby has not flushed');

# ==========================================================================
# 8b. Restart the apply worker while the commit is still held.  The
#     replacement resumes from the local origin, which already includes the
#     held commit, but must not report it to the publisher yet.
# ==========================================================================
my $old_apply = apply_worker_pid(2, 'sub_n2_n1', 20);
ok($old_apply, "found apply worker pid ($old_apply)");
psql_or_bail(2, "SELECT pg_terminate_backend($old_apply)");
my $new_apply = wait_until(60, 1, sub {
    my $p = apply_worker_pid(2, 'sub_n2_n1', 1);
    return $p && $p ne $old_apply;
});
ok($new_apply, 'apply worker restarted');

ok(wait_feedback_cycles(3),
    'publisher received feedback from the restarted apply worker');

my $advanced2 = scalar_query(1,
    "SELECT bool_or(confirmed_flush_lsn >= '$held_lsn'::pg_lsn) "
  . "FROM pg_replication_slots WHERE $slot_where");
$advanced2 =~ s/\s+//g;
is($advanced2, 'f',
    'publisher slot did NOT advance past the held change after an apply worker restart');

# ==========================================================================
# 9. Resume the standby: the slot must catch up
# ==========================================================================
kill('CONT', $wr_pid);
$wr_stopped = 0;

# The apply worker polls for the release while commits are held, so the slot must
# catch up promptly and not only on the next publisher keepalive.
my $resumed = wait_until(15, 1, sub {
    my $r = scalar_query(1,
        "SELECT bool_and(confirmed_flush_lsn >= '$held_lsn'::pg_lsn) "
      . "FROM pg_replication_slots WHERE $slot_where");
    $r =~ s/\s+//g;
    return $r eq 't';
});
ok($resumed, 'publisher slot advances after the sync standby resumes');

# ==========================================================================
# 10. A subscriber of another node named next to the physical standby
#
# n1 subscribes to n2 and n2 lists that subscription together with the
# standby.  The subscriber is not a failover target, so the hold must still
# wait for the standby alone.
# ==========================================================================
psql_or_bail(1, "SELECT spock.sub_create(
    'sub_n1_n2',
    'host=$host dbname=$dbname port=$subscriber_port user=$db_user password=$db_password',
    ARRAY['default','default_insert_only','ddl_sql'],
    false, false
)");
my $sub2_up = wait_until(60, 2, sub {
    my $s = scalar_query(1,
        "SELECT sub_enabled FROM spock.subscription WHERE sub_name = 'sub_n1_n2'");
    $s =~ s/\s+//g;
    return $s eq 't';
});
ok($sub2_up, 'Subscription sub_n1_n2 active on n1');

my $sub2_slot = scalar_query(1,
    "SELECT sub_slot_name FROM spock.subscription WHERE sub_name = 'sub_n1_n2'");
$sub2_slot =~ s/\s+//g;
psql_or_bail(2,
    "ALTER SYSTEM SET synchronous_standby_names = 'walreceiver, $sub2_slot'");
psql_or_bail(2, "SELECT pg_reload_conf()");
my $sub2_walsender = wait_until(30, 1, sub {
    my $c = scalar_query(2,
        "SELECT count(*) FROM pg_stat_replication WHERE application_name = '$sub2_slot'");
    $c =~ s/\s+//g;
    return $c > 0;
});
ok($sub2_walsender, 'n1 subscription is connected to n2 and named as a standby');

$wr_pid = qport($pg_bin, $host, $standby_port, $dbname, $db_user,
    "SELECT pid FROM pg_stat_wal_receiver");
$wr_pid =~ s/\s+//g;
$wr_stopped = 1;
kill('STOP', $wr_pid);

psql_or_bail(1, "INSERT INTO hold_test VALUES (3, 'held_mixed')");
my $applied3 = wait_until(30, 1, sub {
    my $v = scalar_query(2, "SELECT v FROM hold_test WHERE id = 3");
    $v =~ s/\s+//g;
    return $v eq 'held_mixed';
});
ok($applied3, 'second held row applied locally on n2');

my $held_lsn3 = scalar_query(2,
    "SELECT max(remote_lsn) FROM pg_replication_origin_status "
  . "WHERE external_id <> ''");
$held_lsn3 =~ s/\s+//g;

ok(wait_feedback_cycles(3),
    'publisher received feedback while the commit is held (mixed names)');
my $advanced3 = scalar_query(1,
    "SELECT bool_or(confirmed_flush_lsn >= '$held_lsn3'::pg_lsn) "
  . "FROM pg_replication_slots WHERE $slot_where");
$advanced3 =~ s/\s+//g;
is($advanced3, 'f',
    'publisher slot did NOT advance while the physical standby is behind, '
  . 'although the subscriber is a listed standby');

kill('CONT', $wr_pid);
$wr_stopped = 0;
my $resumed3 = wait_until(15, 1, sub {
    my $r = scalar_query(1,
        "SELECT bool_and(confirmed_flush_lsn >= '$held_lsn3'::pg_lsn) "
      . "FROM pg_replication_slots WHERE $slot_where");
    $r =~ s/\s+//g;
    return $r eq 't';
});
ok($resumed3, 'publisher slot advances after the physical standby resumes (mixed names)');

# ==========================================================================
# Cleanup
# ==========================================================================
system_maybe("$pg_bin/psql", '-h', $host, '-p', $subscriber_port,
    '-d', $dbname, '-U', $db_user,
    '-c', "ALTER SYSTEM RESET synchronous_standby_names");
system_maybe("$pg_bin/psql", '-h', $host, '-p', $subscriber_port,
    '-d', $dbname, '-U', $db_user,
    '-c', "ALTER SYSTEM RESET synchronous_commit");
system_maybe("$pg_bin/psql", '-h', $host, '-p', $subscriber_port,
    '-d', $dbname, '-U', $db_user,
    '-c', "SELECT pg_reload_conf()");

system_maybe("$pg_bin/psql", '-h', $host, '-p', $publisher_port,
    '-d', $dbname, '-U', $db_user,
    '-c', "ALTER SYSTEM RESET wal_sender_timeout");
system_maybe("$pg_bin/psql", '-h', $host, '-p', $publisher_port,
    '-d', $dbname, '-U', $db_user,
    '-c', "SELECT pg_reload_conf()");

system("$pg_bin/pg_ctl stop -D $standby_datadir -m immediate >> /dev/null 2>&1");
system("rm -rf $standby_datadir 2>/dev/null");

destroy_cluster('Destroy test cluster');
done_testing();
