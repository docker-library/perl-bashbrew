use Mojo::Base -strict;

use File::Temp ();
use Test::More;

require_ok('Bashbrew');
Bashbrew->import('bashbrew');

# a fake "bashbrew" in PATH that prints its arguments (one per line), then exits with the code from $FAKE_BASHBREW_EXIT
my $dir = File::Temp->newdir;
my $fake = "$dir/bashbrew";
open my $fh, '>', $fake or die "failed to write '$fake': $!";
print $fh <<'EOF';
#!/bin/sh
printf '%s\n' "$@"
exit "${FAKE_BASHBREW_EXIT:-0}"
EOF
close $fh or die "failed to close '$fake': $!";
chmod 0755, $fake or die "failed to chmod '$fake': $!";
local $ENV{PATH} = "$dir:$ENV{PATH}";

is bashbrew('list', 'foo'), "list\nfoo", 'arguments are passed through and the trailing newline is chomped';
is bashbrew('cat', '--format', '{{ . }}; $HOME `id`', 'foo:bar'), "cat\n--format\n{{ . }}; \$HOME `id`\nfoo:bar", 'arguments are not subject to shell interpretation';
is bashbrew(), '', 'no arguments, no output';

{
	local $ENV{FAKE_BASHBREW_EXIT} = 3;
	ok !eval { bashbrew('list', 'foo'); 1 }, 'a nonzero exit code is fatal';
	like $@, qr/^'bashbrew list foo' failed \(exit status 3\)/, 'the error includes the arguments and exit status';
}

{
	local $ENV{PATH} = "$dir/does-not-exist";
	local $SIG{__WARN__} = sub { }; # "Can't exec" noise
	ok !eval { bashbrew('list'); 1 }, 'a missing "bashbrew" is fatal';
	like $@, qr/failed to run 'bashbrew'|'bashbrew list' failed/, 'the error mentions "bashbrew"';
}

done_testing();
