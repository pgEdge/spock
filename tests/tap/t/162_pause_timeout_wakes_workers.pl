use strict;
use warnings;
use Test::More;
use POSIX ();
use Time::HiRes qw(time sleep);
use lib '.';
use lib 't';
use SpockTest qw(
    create_cluster destroy_cluster get_test_config
    psql_or_bail scalar_query wait_for_sub_status
    poll_query_until sync_nodes log_offset log_since
    wait_for_log
);

# =============================================================================
# Test: 162_pause_timeout_wakes_workers.pl
#
# When spock.pause_apply_workers() gives up, the apply workers that did pause
# must go on at once.  They used to sleep on until their own timeout, which
# starts when each of them pauses, so a worker that paused late held up its
# changes for almost another spock.pause_timeout.
#
# n1 applies from n2 and from n3.  Both workers are blocked in a transaction,
# each by a lock on its table.  The pause starts, the worker for n2 is let go
# four seconds later and pauses, and the worker for n3 never does, so the
# pause times out.  The worker for n2 must then apply what n2 wrote meanwhile
# without its own pause running out.  The same holds when the call is
# cancelled, and when nobody resumes the workers and the pause of the first
# one runs out.  A call whose pause another session ends must fail.
# =============================================================================

create_cluster(3, 'Create 3-node Spock cluster');

my $config      = get_test_config();
my $host        = $config->{host};
my $dbname      = $config->{db_name};
my $db_user     = $config->{db_user};
my $db_password = $config->{db_password};
my $pg_bin      = $config->{pg_bin};
my @port        = @{$config->{node_ports}};
my $timeout     = 10;

sub open_psql {
    my ($node) = @_;
    open(my $fh, '|-', "$pg_bin/psql", '-X', '-q', '-h', $host,
        '-p', $port[$node - 1], '-U', $db_user, '-d', $dbname,
        '-o', '/dev/null') or die "cannot start psql on n$node: $!";
    $fh->autoflush(1);
    return $fh;
}

# Run spock.pause_apply_workers() on n1 in the background; finish_pause()
# waits for it and returns what it wrote to stderr.
my $err = "$config->{log_dir}/162_pause_stderr.txt";

sub start_pause {
    my $pid = fork();
    die "fork failed: $!" unless defined $pid;
    if ($pid == 0)
    {
        open(STDOUT, '>', '/dev/null');
        open(STDERR, '>', $err);
        exec("$pg_bin/psql", '-X', '-q', '-h', $host, '-p', $port[0],
            '-U', $db_user, '-d', $dbname,
            '-c', 'SELECT spock.pause_apply_workers()') or POSIX::_exit(127);
    }
    ok(poll_query_until(1,
        "SELECT count(*) FROM pg_stat_activity WHERE state = 'active' " .
        "AND query = 'SELECT spock.pause_apply_workers()'", '1', 30),
        'the pause waits for the workers');
    return $pid;
}

sub finish_pause {
    my ($pid) = @_;
    waitpid($pid, 0);
    open(my $fh, '<', $err) or die "cannot read $err: $!";
    local $/;
    my $text = <$fh> // '';
    close($fh);
    return $text;
}

psql_or_bail(1, "ALTER SYSTEM SET spock.pause_timeout = $timeout");
psql_or_bail(1, "SELECT pg_reload_conf()");

my %lock;
for my $n (2, 3)
{
    psql_or_bail(1, "SELECT spock.sub_create('sub_n1_n$n', " .
        "'host=$host dbname=$dbname port=$port[$n - 1] user=$db_user " .
        "password=$db_password', " .
        "ARRAY['default', 'default_insert_only', 'ddl_sql'], false, false)");
    ok(wait_for_sub_status(1, "sub_n1_n$n", 'replicating', 60),
        "n1 replicates from n$n");
    psql_or_bail($n, "CREATE TABLE from_n$n (id int PRIMARY KEY)");
    ok(sync_nodes($n, 1), "n1 has the table from n$n");
}

# ---------- block both workers in a transaction ----------

for my $n (2, 3)
{
    $lock{$n} = open_psql(1);
    print { $lock{$n} } "BEGIN;\nLOCK TABLE from_n$n IN ACCESS EXCLUSIVE MODE;\n";
    ok(poll_query_until(1,
        "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE relation = " .
        "'from_n$n'::regclass AND mode = 'AccessExclusiveLock' AND granted)",
        't', 30), "from_n$n is locked on n1");
    psql_or_bail($n, "INSERT INTO from_n$n VALUES (1)");
    ok(poll_query_until(1,
        "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE relation = " .
        "'from_n$n'::regclass AND NOT granted)", 't', 30),
        "the worker for n$n is blocked in a transaction");
}

# ---------- one worker pauses late, the other never ----------

my $log = log_offset(1);
my $start = time();
my $pauser = start_pause();
sleep(4);
print { $lock{2} } "COMMIT;\n";
close($lock{2});
ok(poll_query_until(1, "SELECT count(*) FROM from_n2", '1', 5),
    'the worker for n2 finished its transaction');
psql_or_bail(2, "INSERT INTO from_n2 VALUES (2)");
sleep(2);
is(scalar_query(1, "SELECT count(*) FROM from_n2"), '1',
    'the worker for n2 is paused');

my $message = finish_pause($pauser);
my $gave_up = time() - $start;
like($message, qr/timed out waiting for apply workers to pause/,
    'the pause timed out');
cmp_ok($gave_up, '>=', $timeout, 'the pause waited for its timeout');

# ---------- the paused worker goes on at once, also after a cancel ----------

ok(poll_query_until(1, "SELECT count(*) FROM from_n2", '2', 30),
    'the worker for n2 applied what n2 wrote during the pause');
unlike(log_since(1, $log), qr/apply worker pause timed out/,
    'no worker slept until its own timeout');

# The worker for n2 is idle now and pauses at once.  A call that is cancelled
# must let it go on as well.
$log = log_offset(1);
system("$pg_bin/psql", '-X', '-q', '-h', $host, '-p', $port[0],
    '-U', $db_user, '-d', $dbname, '-c', "SET statement_timeout = '3s'",
    '-c', 'SELECT spock.pause_apply_workers()');
ok(wait_for_log(1, qr/canceling statement due to statement timeout/, $log),
    'a pause was cancelled');
psql_or_bail(2, "INSERT INTO from_n2 VALUES (3)");
ok(poll_query_until(1, "SELECT count(*) FROM from_n2", '3', 30),
    'the worker for n2 applies after the cancelled pause');
unlike(log_since(1, $log), qr/apply worker pause timed out/,
    'no worker slept until its own timeout after the cancel');

# ---------- a pause that another session ends ----------

# The worker for n3 is still blocked, so the call waits until the other
# session resumes the workers.
$start = time();
$pauser = start_pause();
sleep(1);
psql_or_bail(1, "SELECT spock.resume_apply_workers()");
like(finish_pause($pauser), qr/the pause ended before all apply workers had paused/,
    'the call fails when another session ends its pause');
cmp_ok(time() - $start, '<', $timeout, 'it did not wait for its timeout');

# The other session can also start a pause of its own right away.  The first
# call must fail and leave that pause alone.
$start = time();
$pauser = start_pause();
sleep(1);
my $other = open_psql(1);
print $other "SELECT spock.resume_apply_workers(), spock.pause_apply_workers();\n";
like(finish_pause($pauser), qr/the pause ended before all apply workers had paused/,
    'the call fails when another session replaces its pause');
cmp_ok(time() - $start, '<', $timeout / 2, 'it noticed that at once');
sleep(1);
is(scalar_query(1,
    "SELECT count(*) FROM pg_stat_activity WHERE state = 'active' " .
    "AND query LIKE 'SELECT spock.resume_apply_workers(), %'"), '1',
    'the pause of the other session goes on');
psql_or_bail(1, "SELECT spock.resume_apply_workers()");
close($other);

print { $lock{3} } "COMMIT;\n";
close($lock{3});
ok(poll_query_until(1, "SELECT count(*) FROM from_n3", '1', 30),
    'the worker for n3 applied its transaction');

# ---------- a pause that nobody ends ----------

# The worker for n3 pauses at once, the one for n2 four seconds later.  The
# call succeeds, but nobody resumes the workers.  The worker for n3 times out
# first and must wake the one for n2.
$lock{2} = open_psql(1);
print { $lock{2} } "BEGIN;\nLOCK TABLE from_n2 IN ACCESS EXCLUSIVE MODE;\n";
ok(poll_query_until(1,
    "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE relation = " .
    "'from_n2'::regclass AND mode = 'AccessExclusiveLock' AND granted)",
    't', 30), 'from_n2 is locked on n1');
psql_or_bail(2, "INSERT INTO from_n2 VALUES (4)");
ok(poll_query_until(1,
    "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE relation = " .
    "'from_n2'::regclass AND NOT granted)", 't', 30),
    'the worker for n2 is blocked in a transaction');

$log = log_offset(1);
$pauser = start_pause();
sleep(4);
print { $lock{2} } "COMMIT;\n";
close($lock{2});
is(finish_pause($pauser), '', 'the call paused both workers');
psql_or_bail(2, "INSERT INTO from_n2 VALUES (5)");
ok(poll_query_until(1, "SELECT count(*) FROM from_n2", '5', 30),
    'the worker for n2 applies after the pause ran out');
ok(wait_for_log(1, qr/apply worker pause timed out/, $log),
    'a worker slept until its timeout');
my $timeouts = () = log_since(1, $log) =~ /apply worker pause timed out/g;
is($timeouts, 1, 'only the first worker slept until its timeout');

destroy_cluster('Destroy test cluster');
done_testing();
