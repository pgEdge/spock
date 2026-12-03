#!/usr/bin/perl
# How the apply worker's hold follows synchronous_standby_names.
#
# The subscriber n2 holds its feedback to the publisher n1 until its physical
# synchronous standbys have flushed the commit, as synchronous_standby_names
# asks for it: FIRST n waits for the n standbys of the highest priority, ANY n
# for any n of them, and a wildcard keeps the configured count however few
# standbys are connected.
#
# n2 has two physical standbys, s1 and s2.  Each case changes the rule and
# freezes (SIGSTOP) or stops standbys, applies a change from n1 on n2, and
# checks whether n1's slot passes it:
#
#   ANY 2 (s1, s2), both healthy        passes
#   FIRST 1 (s1, s2), s1 frozen         held: s1 is the standby that counts
#   ANY 1 (s1, s2), s1 frozen           passes: s2 is enough
#   ANY 2 (s1, s2), s1 frozen           held: two are needed
#   ANY 2 (*), s2 stopped               held: one standby is too few
#
# Copyright (c) 2022-2026, pgEdge, Inc.

use strict;
use warnings;
use Test::More;
use lib '.';
use SpockTest qw(create_cluster destroy_cluster scalar_query psql_or_bail
                 get_test_config poll_query_until system_or_bail);
use File::Temp qw(tempdir);
use IO::Socket::INET;
use Time::HiRes qw(time sleep);

create_cluster(2, 'Create 2-node cluster');

my $config     = get_test_config();
my $host       = $config->{host};
my $node_ports = $config->{node_ports};
my $dbname     = $config->{db_name};
my $db_user    = $config->{db_user};
my $pg_bin     = $config->{pg_bin};

my %standby;    # name => { dir, port, pid of its WAL receiver }
my $sync_names_set = 0;

# Resume the standbys and stop them, and do not leave n2 waiting for them while
# the cluster is taken down.
END
{
    local $?;
    for my $s (values %standby)
    {
        kill 'CONT', $s->{walrcv} if $s->{walrcv};
    }
    if ($sync_names_set)
    {
        system("$pg_bin/psql -X -q -p $node_ports->[1] -d $dbname "
             . "-c \"ALTER SYSTEM RESET synchronous_standby_names\" "
             . "-c \"SELECT pg_reload_conf()\" >/dev/null 2>&1");
    }
    for my $s (values %standby)
    {
        system("$pg_bin/pg_ctl stop -D $s->{dir} -m immediate >/dev/null 2>&1");
        system("rm -rf $s->{dir} 2>/dev/null");
    }
}

sub free_port
{
    my $sock = IO::Socket::INET->new(Listen => 1, LocalAddr => '127.0.0.1',
                                     LocalPort => 0, Proto => 'tcp')
        or die "cannot find a free port: $!";
    my $port = $sock->sockport;
    close($sock);
    return $port;
}

# Wait until the publisher has received $n further feedback messages from the
# subscriber's apply worker, so that a slot which stays put has been offered
# several chances to advance.
sub wait_feedback_cycles
{
    my ($n) = @_;
    my $last = scalar_query(1, "SELECT max(reply_time) FROM pg_stat_replication");
    my $seen = 0;
    my $deadline = time() + 60;
    while (time() < $deadline)
    {
        my $t = scalar_query(1, "SELECT max(reply_time) FROM pg_stat_replication");
        if ($t ne $last) { $last = $t; $seen++; }
        return 1 if $seen >= $n;
        sleep(0.5);
    }
    return 0;
}

sub start_standby
{
    my ($name) = @_;
    my $dir  = tempdir("spock_quorum_${name}_XXXXXX", TMPDIR => 1, CLEANUP => 0);
    my $port = free_port();
    $standby{$name} = { dir => $dir, port => $port };

    system_or_bail("$pg_bin/pg_basebackup", '-D', $dir, '-h', $host,
        '-p', $node_ports->[1], '-U', $db_user, '-X', 'stream', '-c', 'fast');
    open(my $conf, '>>', "$dir/postgresql.conf")
        or die "Cannot open standby postgresql.conf: $!";
    print $conf "port = $port\n";
    print $conf "hot_standby = on\n";
    print $conf "primary_conninfo = 'host=$host port=$node_ports->[1] "
              . "user=$db_user application_name=$name'\n";
    close($conf);
    open(my $signal, '>', "$dir/standby.signal")
        or die "Cannot create standby.signal: $!";
    close($signal);
    system_or_bail("$pg_bin/pg_ctl", 'start', '-D', $dir,
                   '-l', "$dir/startup.log", '-w');

    my $pid = `$pg_bin/psql -X -At -h $host -p $port -d $dbname -U $db_user -c "SELECT pid FROM pg_stat_wal_receiver"`;
    chomp($pid);
    $pid =~ /^\d+$/ or die "standby $name has no WAL receiver";
    $standby{$name}{walrcv} = $pid;
}

sub freeze { kill 'STOP', $standby{$_[0]}{walrcv} }
sub thaw   { kill 'CONT', $standby{$_[0]}{walrcv} }

my $row = 0;
my $last_lsn;

# Apply one change from n1 on n2 and report whether n1's slot passes it.
# Returns true if it did, within $wait seconds.
sub slot_passes_change
{
    my ($wait) = @_;
    $row++;
    psql_or_bail(1, "INSERT INTO quorum_t VALUES ($row)");
    poll_query_until(2, "SELECT count(*) FROM quorum_t WHERE id = $row", '1', 30)
        or die "change $row was not applied on n2";
    my $lsn = scalar_query(2, "SELECT max(remote_lsn) "
                            . "FROM pg_replication_origin_status "
                            . "WHERE external_id <> ''");
    $lsn =~ m{^[0-9A-F]+/[0-9A-F]+$}i or die "no origin position: $lsn";
    $last_lsn = $lsn;
    wait_feedback_cycles(3) or die 'n1 received no feedback from n2';
    return slot_at_last_change($wait);
}

# Has n1's slot reached the last change, within $wait seconds?
sub slot_at_last_change
{
    my ($wait) = @_;
    return poll_query_until(1, "SELECT bool_and(confirmed_flush_lsn >= '$last_lsn'::pg_lsn) "
                              . "FROM pg_replication_slots WHERE slot_type = 'logical' "
                              . "AND slot_name LIKE 'spk_${dbname}_n1_%'",
                            't', $wait);
}

sub set_names
{
    my ($names) = @_;
    psql_or_bail(2, "ALTER SYSTEM SET synchronous_standby_names = '$names'");
    psql_or_bail(2, "SELECT pg_reload_conf()");
    $sync_names_set = 1;
    # Let the reload reach the apply worker.
    sleep(2);
}

# A short keepalive interval on the publisher, so that feedback cycles pass
# quickly.
psql_or_bail(1, "ALTER SYSTEM SET wal_sender_timeout = '4s'");
psql_or_bail(1, "SELECT pg_reload_conf()");

psql_or_bail(2, "SELECT spock.sub_create('sub_n2_n1', "
              . "'host=$host port=$node_ports->[0] dbname=$dbname user=$db_user', "
              . "synchronize_structure := false, synchronize_data := false)");
poll_query_until(2, "SELECT count(*) FROM spock.sub_show_status() "
                  . "WHERE status = 'replicating'", '1', 60)
    or die 'n2 has no replicating subscription';
psql_or_bail(1, "CREATE TABLE quorum_t (id int PRIMARY KEY)");
psql_or_bail(1, "INSERT INTO quorum_t VALUES (0)");
poll_query_until(2, "SELECT count(*) FROM quorum_t WHERE id = 0", '1', 30)
    or die 'quorum_t did not reach n2';

start_standby('s1');
start_standby('s2');
ok(poll_query_until(2, "SELECT count(*) FROM pg_stat_replication "
                     . "WHERE application_name IN ('s1', 's2')", '2', 30),
   'both standbys stream from n2');

set_names('ANY 2 (s1, s2)');
ok(slot_passes_change(30), 'ANY 2 (s1, s2): the slot passes a change both standbys have');

freeze('s1');
set_names('FIRST 1 (s1, s2)');
ok(!slot_passes_change(10),
   'FIRST 1 (s1, s2), s1 frozen: held, s1 is the standby that counts');
thaw('s1');
ok(slot_at_last_change(30), 'the slot catches up when s1 resumes');

freeze('s1');
set_names('ANY 1 (s1, s2)');
ok(slot_passes_change(30), 'ANY 1 (s1, s2), s1 frozen: the slot passes, s2 is enough');

set_names('ANY 2 (s1, s2)');
ok(!slot_passes_change(10), 'ANY 2 (s1, s2), s1 frozen: held, two are needed');
thaw('s1');
ok(slot_at_last_change(30), 'the slot catches up when s1 resumes');

set_names('ANY 2 (*)');
system("$pg_bin/pg_ctl stop -D $standby{s2}{dir} -m fast >/dev/null 2>&1");
delete $standby{s2}{walrcv};
ok(poll_query_until(2, "SELECT count(*) FROM pg_stat_replication "
                     . "WHERE application_name = 's2'", '0', 30),
   's2 is gone from n2');
ok(!slot_passes_change(10),
   'ANY 2 (*), s2 stopped: held, one standby is too few');

# The cluster is taken down with commits that would wait for the standbys.
psql_or_bail(2, "ALTER SYSTEM RESET synchronous_standby_names");
psql_or_bail(2, "SELECT pg_reload_conf()");
$sync_names_set = 0;

destroy_cluster('Destroy test cluster');
done_testing();
