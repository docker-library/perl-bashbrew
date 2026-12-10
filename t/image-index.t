use Mojo::Base -strict, -signatures;

use Digest::SHA ();
use Storable qw( dclone );
use Test::More;

use Bashbrew::ImageIndex qw(
	arch_descriptors
	build_index
	manifest_blob_digests
	needs_os_version
	sort_manifests
);
use Bashbrew::RegistryUserAgent;

use constant {
	LIST => Bashbrew::RegistryUserAgent::MEDIA_MANIFEST_LIST,
	V2 => Bashbrew::RegistryUserAgent::MEDIA_MANIFEST_V2,
	INDEX => Bashbrew::RegistryUserAgent::MEDIA_OCI_INDEX_V1,
	OCI => Bashbrew::RegistryUserAgent::MEDIA_OCI_MANIFEST_V1,
};

# "sha256:" followed by 64 copies of a hex digit
sub digest ($char) { return 'sha256:' . ($char x 64) }

my ($a1, $b2, $c3, $d4, $e5, $f6) = map { digest($_) } qw( a b c d e f );

# what "get_manifest_p" gives us for an image index
sub index_data (@descriptors) {
	return { mediaType => INDEX, digest => digest('0'), size => 1234, manifest => { schemaVersion => 2, mediaType => INDEX, manifests => \@descriptors } };
}

sub platform_of ($descriptor) { return join '/', map { $descriptor->{platform}{$_} // () } qw( os architecture variant os.version ) }

# arch_descriptors: the basics
{
	my @got = arch_descriptors('amd64', index_data(
		{ mediaType => OCI, digest => $a1, size => 100, platform => { os => 'linux', architecture => 'amd64' }, urls => [ 'https://example.com' ], artifactType => 'foo' },
	));
	is_deeply \@got, [
		{ mediaType => OCI, digest => $a1, size => 100, platform => { os => 'linux', architecture => 'amd64' } },
	], 'basic index: fields we do not care about are dropped';
}

# a single image (instead of an index)
{
	my @got = arch_descriptors('arm64v8', { mediaType => V2, digest => $a1, size => 4321, manifest => { schemaVersion => 2 } });
	is_deeply \@got, [
		{ mediaType => V2, digest => $a1, size => 4321, platform => { os => 'linux', architecture => 'arm64', variant => 'v8' } },
	], 'single image: platform comes from the architecture';
}

# missing platform (or parts of it) are filled in from the architecture
{
	my @got = arch_descriptors('s390x', index_data(
		{ mediaType => OCI, digest => $a1, size => 1 },
		{ mediaType => OCI, digest => $b2, size => 2, platform => {} },
		{ mediaType => OCI, digest => $c3, size => 3, platform => { architecture => 's390x' } },
		{ mediaType => OCI, digest => $d4, size => 4, platform => { os => 'linux' } },
	));
	is_deeply [ map { platform_of($_) } @got ], [ ('linux/s390x') x 4 ], 'missing platform parts are filled in';
}

# only the platform we expect (so one architecture cannot inject anything for another)
{
	my @got = arch_descriptors('riscv64', index_data(
		{ mediaType => OCI, digest => $a1, size => 1, platform => { os => 'linux', architecture => 'amd64' } },
		{ mediaType => OCI, digest => $b2, size => 2, platform => { os => 'linux', architecture => 'riscv64' } },
		{ mediaType => OCI, digest => $c3, size => 3, platform => { os => 'windows', architecture => 'riscv64' } },
		{ mediaType => OCI, digest => $d4, size => 4, platform => { os => 'linux', architecture => 'riscv64', variant => 'rva20u64' } },
		{ mediaType => INDEX, digest => $e5, size => 5, platform => { os => 'linux', architecture => 'riscv64' } },
	));
	is_deeply [ map { $_->{digest} } @got ], [ $b2, $d4 ], 'only images for exactly the platform we expect (no nested indexes, either)';
	is_deeply [ map { platform_of($_) } @got ], [ 'linux/riscv64', 'linux/riscv64/rva20u64' ], 'a variant is only overridden when the architecture says what it should be (and riscv64 does not)';
}

# variants are normalized to what we expect
{
	my @got = arch_descriptors('arm32v7', index_data(
		{ mediaType => OCI, digest => $a1, size => 1, platform => { os => 'linux', architecture => 'arm', variant => 'v6' } },
		{ mediaType => OCI, digest => $b2, size => 2, platform => { os => 'linux', architecture => 'arm' } },
		{ mediaType => OCI, digest => $c3, size => 3, platform => { os => 'linux', architecture => 'arm', variant => 'v7' } },
	));
	is_deeply [ map { platform_of($_) } @got ], [ ('linux/arm/v7') x 3 ], 'variant is overridden by the one for the architecture';
}

# Windows keeps its "os.version" (and everything else about its platform)
{
	my @got = arch_descriptors('windows-amd64', index_data(
		{ mediaType => V2, digest => $a1, size => 1, platform => { os => 'windows', architecture => 'amd64', 'os.version' => '10.0.20348.2227' } },
		{ mediaType => V2, digest => $b2, size => 2, platform => { os => 'windows', architecture => 'amd64' } },
		{ mediaType => V2, digest => $c3, size => 3, platform => { os => 'linux', architecture => 'amd64' } },
	));
	is_deeply [ map { platform_of($_) } @got ], [ 'windows/amd64/10.0.20348.2227', 'windows/amd64' ], 'os.version is kept';
	is_deeply [ map { needs_os_version($_) ? 1 : 0 } @got ], [ 0, 1 ], 'only the Windows image without os.version needs it';
}
{
	my @images = (
		{ mediaType => OCI, platform => { os => 'linux', architecture => 'amd64' } },
		{ mediaType => OCI, platform => { os => 'windows', architecture => 'amd64' } },
		{ mediaType => OCI, platform => { os => 'windows', architecture => 'amd64', 'os.version' => '10.0.1' } },
		{ mediaType => OCI, platform => { os => 'unknown', architecture => 'unknown' } },
		{ mediaType => INDEX, platform => { os => 'windows', architecture => 'amd64' } },
	);
	is_deeply [ map { needs_os_version($_) ? 1 : 0 } @images ], [ 0, 1, 0, 0, 0 ], 'needs_os_version';
}

# malformed entries are dropped
{
	my @got = arch_descriptors('amd64', index_data(
		'string', undef, [], 42,
		{ mediaType => OCI, digest => $a1, size => 1 }, # (the only good one)
		{ digest => $b2, size => 2 },
		{ mediaType => OCI, size => 3 },
		{ mediaType => OCI, digest => $c3 },
		{ mediaType => OCI, digest => $d4, size => 0 },
		{ mediaType => OCI, digest => $e5, size => 5, platform => 'linux/amd64' },
		{ mediaType => OCI, digest => $f6, size => 6, platform => [ 'linux' ] },
		{ mediaType => OCI, digest => digest('7'), size => 7, annotations => 'nope' },
	));
	is_deeply [ map { $_->{digest} } @got ], [ $a1 ], 'malformed entries are dropped (instead of causing trouble)';
}
is_deeply [ arch_descriptors('amd64', index_data()) ], [], 'empty index';

# unknown media types and broken indexes are errors
for my $case (
	[ 'unknown mediaType' => { mediaType => 'application/example', digest => $a1, size => 1, manifest => {} }, qr/unknown mediaType 'application\/example'/ ],
	[ 'index without manifests' => { mediaType => INDEX, digest => $a1, size => 1, manifest => { schemaVersion => 2 } }, qr/index is missing 'manifests'/ ],
	[ 'index with non-array manifests' => { mediaType => LIST, digest => $a1, size => 1, manifest => { schemaVersion => 2, manifests => {} } }, qr/index is missing 'manifests'/ ],
) {
	my ($name, $data, $err) = @$case;
	ok !eval { arch_descriptors('amd64', $data); 1 }, "$name: dies";
	isa_ok $@, 'Bashbrew::Error', "$name: error";
	is $@->level, 'tag', "$name: tag-level";
	like "$@", $err, "$name: right message";
}

# digests end up in URLs, so bad ones are errors (but only for the entries we actually use)
for my $bad ('sha256:nope', 'sha256:' . ('a' x 63), 'sha384:' . ('a' x 96), 'sha256:' . ('A' x 64), digest('a') . '&from=other/repo', "sha256:../../etc/passwd", 'foo') {
	ok !eval { arch_descriptors('amd64', index_data({ mediaType => OCI, digest => $bad, size => 1 })); 1 }, "bad digest dies: $bad";
	isa_ok $@, 'Bashbrew::Error', "bad digest error: $bad";
	like "$@", qr/^invalid descriptor for 'amd64': /, "bad digest error message: $bad";
}
{
	my @got = arch_descriptors('amd64', index_data(
		{ mediaType => OCI, digest => 'garbage', size => 1, platform => { os => 'linux', architecture => 'arm64' } },
		{ mediaType => INDEX, digest => 'garbage', size => 1 },
		{ mediaType => OCI, digest => $a1, size => 1 },
	));
	is_deeply [ map { $_->{digest} } @got ], [ $a1 ], 'bad digests for entries we do not use are fine';
}

# attestations: only for images we are including, and only if they look right
{
	my $attestation = sub ($digest, $subject, %opt) {
		return {
			mediaType => OCI,
			digest => $digest,
			size => 10,
			platform => { os => 'unknown', architecture => 'unknown' },
			annotations => { 'vnd.docker.reference.digest' => $subject, 'vnd.docker.reference.type' => 'attestation-manifest' },
			%opt,
		};
	};
	my $other = digest('9');
	my @got = arch_descriptors('amd64', index_data(
		$attestation->($b2, $a1), # comes first in the input...
		{ mediaType => OCI, digest => $a1, size => 1, platform => { os => 'linux', architecture => 'amd64' } },
		$attestation->($c3, $other), # (attests to something we do not have)
		$attestation->($d4, $a1, annotations => { 'vnd.docker.reference.digest' => $a1 }), # (no type)
		$attestation->($e5, $a1, mediaType => V2), # (not an OCI manifest)
		$attestation->($f6, $a1, platform => { os => 'linux', architecture => 'unknown' }), # (not "unknown/unknown")
		{ mediaType => OCI, digest => digest('8'), size => 10, platform => { os => 'unknown', architecture => 'unknown' } }, # (no annotations)
	));
	is_deeply [ map { $_->{digest} } @got ], [ $a1, $b2 ], 'images come first, followed by the attestations for them';
	is_deeply $got[1]{annotations}, { 'vnd.docker.reference.digest' => $a1, 'vnd.docker.reference.type' => 'attestation-manifest' }, 'attestation annotations are kept';
	is_deeply $got[1]{platform}, { os => 'unknown', architecture => 'unknown' }, 'attestation platform is left alone';
}

# annotations on regular images are kept, but only when they are there
{
	my @got = arch_descriptors('amd64', index_data(
		{ mediaType => OCI, digest => $a1, size => 1, annotations => { foo => 'bar' } },
		{ mediaType => OCI, digest => $b2, size => 2, annotations => undef },
		{ mediaType => OCI, digest => $c3, size => 3 },
	));
	is_deeply [ map { exists $_->{annotations} ? 1 : 0 } @got ], [ 1, 0, 0 ], 'annotations are only present when they were given';
	is_deeply $got[0]{annotations}, { foo => 'bar' }, 'annotations are kept';
}

# the (cached!) manifest we were given is never modified
{
	my $data = index_data(
		{ mediaType => OCI, digest => $a1, size => 1, platform => { architecture => 'arm', variant => 'v6' }, annotations => { foo => 'bar' } },
		{ mediaType => OCI, digest => $b2, size => 2, annotations => undef },
	);
	my $before = dclone($data);
	my @got = arch_descriptors('arm32v7', $data);
	is scalar(@got), 2, 'non-mutation: got results';
	is_deeply $data, $before, 'non-mutation: the input is untouched';
	$got[0]{platform}{variant} = 'changed';
	$got[0]{annotations}{foo} = 'changed';
	is_deeply $data, $before, 'non-mutation: changing the output does not change the input either';
}

# manifest_blob_digests
is_deeply [ manifest_blob_digests({ config => { digest => $a1 }, layers => [ { digest => $b2 }, { digest => $c3 } ] }) ], [ $a1, $b2, $c3 ], 'blobs: config and layers';
is_deeply [ manifest_blob_digests({ config => { digest => $a1 }, layers => [ { digest => $b2, urls => [ 'https://example.com/foreign' ] }, { digest => $c3 } ] }) ], [ $a1, $c3 ], 'blobs: foreign layers (with URLs) are skipped';
is_deeply [ manifest_blob_digests({ config => { digest => $a1 } }) ], [ $a1 ], 'blobs: no layers is fine';
for my $case (
	[ 'invalid config digest' => { config => { digest => 'nope' }, layers => [] } ],
	[ 'invalid layer digest' => { config => { digest => $a1 }, layers => [ { digest => $b2 }, { digest => 'sha256:' . ('b' x 63) } ] } ],
	[ 'missing config' => { layers => [ { digest => $b2 } ] } ],
	[ 'missing layer digest' => { config => { digest => $a1 }, layers => [ {} ] } ],
	[ 'injection in layer digest' => { config => { digest => $a1 }, layers => [ { digest => digest('b') . '&from=other/repo' } ] } ],
) {
	my ($name, $manifest) = @$case;
	ok !eval { manifest_blob_digests($manifest); 1 }, "blobs: $name: dies";
	isa_ok $@, 'Bashbrew::Error', "blobs: $name: error";
}

# sort_manifests
sub win ($arch, $version, $digest = undef) {
	return { mediaType => V2, digest => $digest // digest('1'), size => 1, platform => { os => 'windows', architecture => $arch, ($version ? ('os.version' => $version) : ()) } };
}
sub lin ($arch, $variant = undef, $digest = undef) {
	return { mediaType => OCI, digest => $digest // digest('2'), size => 1, platform => { os => 'linux', architecture => $arch, ($variant ? (variant => $variant) : ()) } };
}
sub att ($subject) {
	return { mediaType => OCI, digest => digest('3'), size => 1, platform => { os => 'unknown', architecture => 'unknown' }, annotations => { 'vnd.docker.reference.digest' => $subject, 'vnd.docker.reference.type' => 'attestation-manifest' } };
}
sub versions (@manifests) { return [ map { $_->{platform}{'os.version'} // $_->{platform}{architecture} } @manifests ] }

is_deeply versions(sort_manifests()), [], 'sort: empty list';
is_deeply versions(sort_manifests(win('amd64', '10.0.1'))), [ '10.0.1' ], 'sort: one item';
is_deeply versions(sort_manifests(
	win('amd64', '10.0.14393.6796'),
	win('amd64', '10.0.20348.2340'),
	win('amd64', '10.0.17763.5576'),
)), [ '10.0.20348.2340', '10.0.17763.5576', '10.0.14393.6796' ], 'sort: Windows versions newest first';
is_deeply versions(sort_manifests(
	win('amd64', '10.0.9'),
	win('amd64', '10.0.10'),
	win('amd64', '10.0.100'),
	win('amd64', '9.9.9'),
	win('amd64', '10.0'),
	win('amd64', '10.0.10.1'),
)), [ '10.0.100', '10.0.10.1', '10.0.10', '10.0.9', '10.0', '9.9.9' ], 'sort: versions are compared by number, not by character';
{
	# ties stay in their original order
	my @sorted = sort_manifests(
		win('amd64', '10.0.2', digest('a')),
		win('amd64', '10.0.2', digest('b')),
		win('amd64', '10.0.3', digest('c')),
		win('amd64', '10.0.2', digest('d')),
	);
	is_deeply [ map { substr($_->{digest}, 7, 1) } @sorted ], [ 'c', 'a', 'b', 'd' ], 'sort: ties keep their original order';
}
is_deeply versions(sort_manifests(
	lin('amd64'),
	lin('arm', 'v5'),
	lin('arm', 'v7'),
	win('amd64', '10.0.1'),
	win('amd64', '10.0.3'),
	win('amd64', '10.0.2'),
	att($a1),
)), [ 'amd64', 'arm', 'arm', '10.0.3', '10.0.2', '10.0.1', 'unknown' ], 'sort: everything else stays exactly where it was';
is_deeply versions(sort_manifests(
	win('amd64', '10.0.1'),
	win('amd64', '10.0.2'),
	win('arm64', '10.0.5'),
	win('arm64', '10.0.6'),
	lin('amd64'),
)), [ '10.0.2', '10.0.1', '10.0.6', '10.0.5', 'amd64' ], 'sort: each architecture is sorted on its own';
is_deeply versions(sort_manifests(
	win('amd64', '10.0.1'),
	win('arm64', '10.0.9'),
	win('amd64', '10.0.2'),
)), [ '10.0.2', '10.0.9', '10.0.1' ], 'sort: positions of other architectures are left alone';
is_deeply versions(sort_manifests(
	win('amd64', '10.0.1'),
	win('amd64', undef),
	win('amd64', '10.0.2'),
)), [ '10.0.2', 'amd64', '10.0.1' ], 'sort: images without an os.version stay in place (and everything else is sorted around them)';
{
	my @input = ( win('amd64', '10.0.1'), win('amd64', '10.0.2') );
	my $before = dclone(\@input);
	sort_manifests(@input);
	is_deeply \@input, $before, 'sort: the input list is not modified';
}
{
	# items without a platform at all are fine
	my @sorted = sort_manifests({ digest => $a1 }, win('amd64', '10.0.1'), win('amd64', '10.0.2'));
	is_deeply [ map { $_->{digest} eq $a1 ? 'none' : $_->{platform}{'os.version'} } @sorted ], [ 'none', '10.0.2', '10.0.1' ], 'sort: items without a platform are left alone';
}

# build_index
{
	my $image = { mediaType => OCI, digest => $a1, size => 123, platform => { os => 'linux', architecture => 'amd64' } };
	my $built = build_index($image);
	my $expected = '{"manifests":[{"digest":"' . $a1 . '","mediaType":"application\/vnd.oci.image.manifest.v1+json","platform":{"architecture":"amd64","os":"linux"},"size":123}],"mediaType":"application\/vnd.oci.image.index.v1+json","schemaVersion":2}';
	is $built->{json}, $expected, 'build_index: exact JSON (keys sorted, so the digest is stable)';
	is $built->{digest}, 'sha256:' . Digest::SHA::sha256_hex($expected), 'build_index: digest of the JSON';
	is $built->{mediaType}, INDEX, 'build_index: OCI image first means an OCI index';
	is $built->{index}{mediaType}, INDEX, 'build_index: index mediaType matches';
	is_deeply $built->{index}{manifests}, [ $image ], 'build_index: manifests';
}
is build_index({ mediaType => V2, digest => $a1, size => 1 })->{mediaType}, LIST, 'build_index: Docker image first means a Docker manifest list';
is build_index({ mediaType => V2, digest => $a1, size => 1 }, { mediaType => OCI, digest => $b2, size => 1 })->{mediaType}, LIST, 'build_index: only the first image matters (Docker)';
is build_index({ mediaType => OCI, digest => $a1, size => 1 }, { mediaType => V2, digest => $b2, size => 1 })->{mediaType}, INDEX, 'build_index: only the first image matters (OCI)';
{
	my $built = build_index();
	is $built->{mediaType}, INDEX, 'build_index: empty means an OCI index';
	is $built->{json}, '{"manifests":[],"mediaType":"application\/vnd.oci.image.index.v1+json","schemaVersion":2}', 'build_index: empty JSON';
}

done_testing();
