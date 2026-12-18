#!/usr/bin/env perl
use Mojo::Base -strict, -signatures;

# this is a replacement for "bashbrew put-shared" (without "--single-arch") to combine many architecture-specific repositories into manifest lists in a separate repository
# for example, combining amd64/bash:latest, arm32v5/bash:latest, ..., s390x/bash:latest into a single library/bash:latest manifest list
# (in a more efficient way than manifest-tool can do generically such that we can reasonably do 3700+ no-op tag pushes individually in ~9 minutes)

# exit codes:
# - 0 -- everything worked
# - 1 -- some tags failed (but everything else was still pushed)
# - 2 -- we gave up early (a fatal error, or too many failures in a row) or were misused

use Getopt::Long;

use Bashbrew::PutMultiarch;
use Bashbrew::RegistryUserAgent;

my $dryRun = '';
my $insecureRegistry = '';
GetOptions(
	'dry-run!' => \$dryRun,
	'insecure!' => \$insecureRegistry,
) or die "error in command line arguments\n";

unless (@ARGV) {
	say {*STDERR} "usage: $0 [--dry-run] [--insecure] namespace/image[:tag] ...";
	exit 2;
}

my $ua = Bashbrew::RegistryUserAgent->new;
$ua->insecure($insecureRegistry);

# TODO make this "die" conditional based on whether we're actually targeting Docker Hub?
$ua->hubProxy($ENV{DOCKERHUB_PUBLIC_PROXY} || die 'missing DOCKERHUB_PUBLIC_PROXY env (https://github.com/tianon/dockerhub-public-proxy)');

my $put = Bashbrew::PutMultiarch->new(ua => $ua, dryRun => $dryRun);

my $summary;
$put->run_p(@ARGV)->then(sub ($result) { $summary = $result })->catch(sub ($err) {
	# (this should never happen, since "run_p" is supposed to handle every error itself)
	say {*STDERR} "ERROR: unexpected: $err";
	exit 2;
})->wait;

# (stderr, so that stdout stays clean for "--dry-run")
say {*STDERR} $_ for $put->summary_lines($summary);
exit $put->exit_code($summary);
