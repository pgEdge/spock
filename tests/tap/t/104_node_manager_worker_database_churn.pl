#!/usr/bin/env perl
#
# 104_node_manager_worker_database_churn.pl - manager workers while databases come and go
#
# tier: daily
#
# The spock supervisor scans pg_database and starts a manager worker for
# every database.  Between reading the tuple and the manager attaching,
# another backend can DROP DATABASE (or mark the database invalid), and the
# manager then died with "cannot connect to invalid database <oid>" or
# "database <oid> does not exist", the supervisor respawned it, and the loop
# fed itself.  start_manager_workers() now revalidates the database right
# before registering the worker.  The test runs six parallel CREATE/DROP
# DATABASE loops for a while, restarts the postmaster in the middle to
# widen the window, and asserts that none of those FATALs and no manager
# "exiting with error" line appear in the log.

use strict;
use warnings;
use lib 't';
use Test::More;
use POSIX ();
use SpockTest qw(create_cluster destroy_cluster node_port pg_bin
                 restart_node log_offset log_matches);

create_cluster(1, 'single node');

my $port    = node_port(1);
my $psql    = pg_bin() . '/psql';
my $offset  = log_offset(1);

my $CHURN_PARALLEL = 6;
my $CHURN_SECONDS  = 20;

my @kids;
for my $w (1 .. $CHURN_PARALLEL) {
    my $pid = fork();
    die "fork failed: $!" unless defined $pid;
    if ($pid == 0) {
        my $deadline = time() + $CHURN_SECONDS;
        my $i = 0;
        while (time() < $deadline) {
            $i++;
            my $name = "churn_w${w}_${i}_$$";
            # No pause between create and drop: the supervisor gets as
            # little time as possible to spawn the manager.
            system($psql, '-X', '-q', '-h', '127.0.0.1', '-p', $port, '-U', 'regression',
                   '-d', 'regression', '-c', "CREATE DATABASE \"$name\"");
            system($psql, '-X', '-q', '-h', '127.0.0.1', '-p', $port, '-U', 'regression',
                   '-d', 'regression', '-c', "DROP DATABASE \"$name\" WITH (FORCE)");
        }
        # Bypass Test::More's END block in the child.
        POSIX::_exit(0);
    }
    push @kids, $pid;
}

# The restart has to land in the middle of the churn window; there is no
# state to poll for, the point is the timing itself.
sleep(int($CHURN_SECONDS / 2));
restart_node(1);
pass('postmaster restarted in the middle of the churn');

waitpid($_, 0) for @kids;
pass("$CHURN_PARALLEL churn loops ran for $CHURN_SECONDS seconds");

is(log_matches(1, qr/FATAL:\s+cannot connect to invalid database/, $offset), 0,
   'no manager failed on an invalid database');
is(log_matches(1, qr/FATAL:\s+database \d+ does not exist/, $offset), 0,
   'no manager failed on a dropped database');
is(log_matches(1, qr/manager worker \[\d+\][^\n]*exiting with error/, $offset), 0,
   'no manager worker exited with an error');

destroy_cluster('teardown');
done_testing();
