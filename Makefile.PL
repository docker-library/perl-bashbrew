use 5.026;

use strict;
use warnings;

use ExtUtils::MakeMaker;

# https://perldoc.perl.org/ExtUtils/MakeMaker.html#Using-Attributes-and-Parameters
WriteMakefile(
	NAME => 'Bashbrew',
	VERSION_FROM => 'lib/Bashbrew.pm',
	TEST_REQUIRES => {
		'Test::More' => 0,
	},
	PREREQ_PM => {
		'Digest::SHA' => 0,
		'EV' => 0,
		'IO::Socket::IP' => 0,
		'IO::Socket::SSL' => 0,
		'IO::Socket::Socks' => 0,
		'List::Util' => '1.45', # "uniq"
		'Net::DNS::Native' => 0,
# intentionally the last 8.x release (upgrading means validating a lot of promise-heavy code, and our tests are not exhaustive enough yet to be confident that nothing breaks)
# https://metacpan.org/release/Mojolicious
		'Mojolicious' => '== 8.73',
	},
	# TODO EXE_FILES ?
);
