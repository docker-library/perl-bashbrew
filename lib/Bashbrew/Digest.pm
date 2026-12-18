package Bashbrew::Digest;
use Mojo::Base -strict, -signatures;

# helpers for "algorithm:hex" content digests ("sha256:xxx", etc)

use Digest::SHA;
use Exporter 'import';
our @EXPORT_OK = qw(
	digest_of
	digest_parse
	digest_verify
);

# https://github.com/opencontainers/image-spec/blob/4feed4a6674e59d301b9294f187ac46acb2de99f/descriptor.md?plain=1#L145-L147
# (intentionally just the registered algorithms that core Perl can do for us; no sha384 since it is not registered, and no blake3 since it is not in core Perl)
my %algorithms = (
	sha256 => { hexLength => 64, hex => \&Digest::SHA::sha256_hex },
	sha512 => { hexLength => 128, hex => \&Digest::SHA::sha512_hex },
);

# input: "algorithm:hex" digest string
# output: ($algorithm, $hex) -- dies if the digest is malformed or uses an unsupported algorithm
sub digest_parse ($digest) {
	die 'missing digest' unless defined $digest;
	die "'$digest' is not a valid digest (does not look like 'algorithm:hex')" unless $digest =~ m{
		^
		([a-z0-9]+) # algorithm ("sha256", etc)
		[:]
		([0-9a-f]+) # lowercase hex
		\z
	}x;
	my ($algorithm, $hex) = ($1, $2);
	my $info = $algorithms{$algorithm} or die "'$digest' uses an unsupported digest algorithm (supported: @{[ join ', ', sort keys %algorithms ]})";
	die "'$digest' is not a valid $algorithm digest (expected $info->{hexLength} hex characters)" unless length($hex) == $info->{hexLength};
	return ($algorithm, $hex);
}

# input: algorithm name and the (raw bytes) content to digest
# output: "algorithm:hex" digest string
sub digest_of ($algorithm, $bytes) {
	my $info = $algorithms{$algorithm} or die "unsupported digest algorithm: $algorithm";
	return $algorithm . ':' . $info->{hex}->($bytes);
}

# input: "algorithm:hex" digest string and the (raw bytes) content it should describe
# output: true if the content matches (dies if the digest itself is malformed or unsupported)
sub digest_verify ($digest, $bytes) {
	my ($algorithm) = digest_parse($digest);
	return digest_of($algorithm, $bytes) eq $digest;
}

1;
