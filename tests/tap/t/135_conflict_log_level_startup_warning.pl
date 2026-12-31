use strict;
use warnings;
use Test::More;
use lib '.';
use lib 't';
use SpockTest qw(create_cluster destroy_cluster get_test_config
                 scalar_query system_or_bail node_logfile
                 log_offset log_since);

# Verify that a server configured with a removed spock.conflict_log_level
# level warns at startup and falls back to the default "log".

create_cluster(1, 'conflict log level startup warning');

my $cfg     = get_test_config();
my $datadir = $cfg->{node_datadirs}[0];
my $pg_bin  = $cfg->{pg_bin};
my $logfile = node_logfile(1);

open(my $conf, '>>', "$datadir/postgresql.conf")
    or BAIL_OUT("cannot open postgresql.conf: $!");
print $conf "spock.conflict_log_level = 'error'\n";
close($conf);

my $log_start = log_offset(1);

system_or_bail("$pg_bin/pg_ctl", '-D', $datadir, '-l', $logfile,
               '-m', 'fast', '-w', 'restart');

my $log = log_since(1, $log_start);

like($log,
     qr/WARNING:  spock\.conflict_log_level value "error" is no longer supported, using "log" instead/,
     'startup warns about the removed conflict_log_level value');
is(scalar_query(1, 'SHOW spock.conflict_log_level'), 'log',
   'startup uses the default log level');

destroy_cluster('conflict log level startup warning');
done_testing();
