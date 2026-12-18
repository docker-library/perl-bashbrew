use Mojo::Base -strict;

use Test::More;

use Bashbrew::RegistryUserAgent; # (loaded at compile time so we can use its constants below)

use constant {
	LIST => Bashbrew::RegistryUserAgent::MEDIA_MANIFEST_LIST,
	V2 => Bashbrew::RegistryUserAgent::MEDIA_MANIFEST_V2,
	INDEX => Bashbrew::RegistryUserAgent::MEDIA_OCI_INDEX_V1,
	OCI => Bashbrew::RegistryUserAgent::MEDIA_OCI_MANIFEST_V1,
	DOCKER_CONFIG => Bashbrew::RegistryUserAgent::MEDIA_DOCKER_CONFIG,
	OCI_CONFIG => Bashbrew::RegistryUserAgent::MEDIA_OCI_CONFIG_V1,
};

sub detect { Bashbrew::RegistryUserAgent::detect_media_type(@_) }

my $dockerLayer = 'application/vnd.docker.image.rootfs.diff.tar.gzip';
my $ociLayer = 'application/vnd.oci.image.layer.v1.tar+gzip';

my @cases = (
	# the "mediaType" field in the body is authoritative
	{ name => 'explicit docker list',  manifest => { schemaVersion => 2, mediaType => LIST }, expected => LIST },
	{ name => 'explicit docker image', manifest => { schemaVersion => 2, mediaType => V2 }, expected => V2 },
	{ name => 'explicit OCI index',    manifest => { schemaVersion => 2, mediaType => INDEX }, expected => INDEX },
	{ name => 'explicit OCI image',    manifest => { schemaVersion => 2, mediaType => OCI }, expected => OCI },
	{
		name => 'explicit mediaType beats the Content-Type',
		manifest => { schemaVersion => 2, mediaType => OCI },
		contentType => V2,
		expected => OCI,
	},
	{
		name => 'explicit mediaType beats the structure',
		manifest => { schemaVersion => 2, mediaType => INDEX, config => { mediaType => DOCKER_CONFIG }, layers => [] },
		expected => INDEX,
	},

	# a recognized Content-Type is next best (and gets cleaned up first)
	{ name => 'Content-Type only', manifest => { schemaVersion => 2 }, contentType => V2, expected => V2 },
	{
		name => 'Content-Type with parameters and different case',
		manifest => { schemaVersion => 2 },
		contentType => 'Application/VND.OCI.Image.Index.V1+JSON; charset=utf-8',
		expected => INDEX,
	},
	{
		name => 'Content-Type beats the structure',
		manifest => { schemaVersion => 2, manifests => [ { mediaType => V2 } ] },
		contentType => INDEX,
		expected => INDEX,
	},

	# generic Content-Types are ignored, so we fall back to guessing from the structure
	(map {
		{
			name => "generic Content-Type '$_' is ignored",
			manifest => { schemaVersion => 2, manifests => [ { mediaType => V2 } ] },
			contentType => $_,
			expected => LIST,
		}
	} 'text/plain', 'text/json', 'application/json', 'application/octet-stream', 'binary/octet-stream', ''),

	# indexes
	{ name => 'index of docker images',        manifest => { schemaVersion => 2, manifests => [ { mediaType => V2 } ] }, expected => LIST },
	{ name => 'index of OCI images',           manifest => { schemaVersion => 2, manifests => [ { mediaType => OCI } ] }, expected => INDEX },
	{ name => 'empty index',                   manifest => { schemaVersion => 2, manifests => [] }, expected => INDEX },
	{ name => 'index with children missing mediaType', manifest => { schemaVersion => 2, manifests => [ {} ] }, expected => INDEX },
	{
		name => 'index with a mix of garbage and docker children',
		manifest => { schemaVersion => 2, manifests => [ 'nope', undef, { mediaType => OCI }, { mediaType => V2 } ] },
		expected => LIST,
	},

	# images
	{
		name => 'image with a docker config',
		manifest => { schemaVersion => 2, config => { mediaType => DOCKER_CONFIG }, layers => [ { mediaType => $dockerLayer } ] },
		expected => V2,
	},
	{
		name => 'image with an OCI config',
		manifest => { schemaVersion => 2, config => { mediaType => OCI_CONFIG }, layers => [ { mediaType => $ociLayer } ] },
		expected => OCI,
	},
	{
		name => 'image with an OCI config but docker layers (config wins)',
		manifest => { schemaVersion => 2, config => { mediaType => OCI_CONFIG }, layers => [ { mediaType => $dockerLayer } ] },
		expected => OCI,
	},
	{
		name => 'image with an unknown config but docker layers',
		manifest => { schemaVersion => 2, config => { mediaType => 'application/example' }, layers => [ { mediaType => $dockerLayer } ] },
		expected => V2,
	},
	{
		name => 'image with an unknown config and unknown layers',
		manifest => { schemaVersion => 2, config => { mediaType => 'application/example' }, layers => [ { mediaType => 'application/example' } ] },
		expected => OCI,
	},
	{ name => 'image with only layers (no clues)', manifest => { schemaVersion => 2, layers => [] }, expected => OCI },
	{ name => 'image with only a config (no clues)', manifest => { schemaVersion => 2, config => {} }, expected => OCI },

	# errors
	{ name => 'schema1',                   manifest => { schemaVersion => 1, fsLayers => [] }, err => qr/unsupported schemaVersion: 1/ },
	{ name => 'schema1 with a mediaType',  manifest => { schemaVersion => 1, mediaType => V2 }, err => qr/unsupported schemaVersion: 1/ },
	{ name => 'missing schemaVersion',    manifest => { mediaType => V2 }, err => qr/unsupported schemaVersion: \(missing\)/ },
	{ name => 'schemaVersion 3',          manifest => { schemaVersion => 3 }, err => qr/unsupported schemaVersion: 3/ },
	{ name => 'unknown mediaType',        manifest => { schemaVersion => 2, mediaType => 'application/example' }, err => qr/unknown mediaType: application\/example/ },
	{ name => 'mediaType of the wrong type', manifest => { schemaVersion => 2, mediaType => [ V2 ] }, err => qr/unknown mediaType/ },
	{ name => 'index and image both',     manifest => { schemaVersion => 2, manifests => [], layers => [] }, err => qr/both an index and an image/ },
	{ name => 'neither index nor image',  manifest => { schemaVersion => 2, foo => 'bar' }, err => qr/does not look like an index or an image/ },
	{ name => 'manifests is not an array', manifest => { schemaVersion => 2, manifests => {} }, err => qr/does not look like an index or an image/ },
	{ name => 'not an object (array)',    manifest => [ 1, 2, 3 ], err => qr/not a JSON object/ },
	{ name => 'not an object (string)',   manifest => 'foo', err => qr/not a JSON object/ },
	{ name => 'not an object (undef)',    manifest => undef, err => qr/not a JSON object/ },
);
for my $case (@cases) {
	my $mediaType = eval { detect($case->{manifest}, $case->{contentType}) };
	if ($case->{err}) {
		ok !defined $mediaType, "$case->{name}: dies";
		like $@, $case->{err}, "$case->{name}: right error";
	}
	else {
		is $@, '', "$case->{name}: no error";
		is $mediaType, $case->{expected}, "$case->{name}: right mediaType";
	}
}

# helpers built on top of the media types
for my $mediaType (V2, OCI) {
	ok Bashbrew::RegistryUserAgent::is_media_image_manifest($mediaType), "'$mediaType' is an image manifest";
	ok !Bashbrew::RegistryUserAgent::is_media_image_list($mediaType), "'$mediaType' is not an image list";
}
for my $mediaType (LIST, INDEX) {
	ok !Bashbrew::RegistryUserAgent::is_media_image_manifest($mediaType), "'$mediaType' is not an image manifest";
	ok Bashbrew::RegistryUserAgent::is_media_image_list($mediaType), "'$mediaType' is an image list";
}
ok !Bashbrew::RegistryUserAgent::is_media_image_manifest('application/vnd.docker.distribution.manifest.v1+json'), 'schema1 is no longer an image manifest';

# retries
for my $code (408, 429, 500, 502, 503, 504, 599) {
	ok Bashbrew::RegistryUserAgent::is_retryable_code($code), "$code is retryable";
}
for my $code (undef, 0, 200, 201, 204, 301, 400, 401, 403, 404, 409, 422) {
	ok !Bashbrew::RegistryUserAgent::is_retryable_code($code), 'not retryable: ' . ($code // 'undef');
}

sub delay { Bashbrew::RegistryUserAgent::retry_delay(@_) }
cmp_ok delay(1), '==', 0.1, 'first failure waits a little';
cmp_ok delay(2), '==', 0.2, 'exponential backoff (2)';
cmp_ok delay(3), '==', 0.4, 'exponential backoff (3)';
cmp_ok delay(5), '==', 1.6, 'exponential backoff (5)';
cmp_ok delay(8), '==', 10, 'backoff is capped (8)';
cmp_ok delay(50), '==', 10, 'backoff is capped (50)';
cmp_ok delay(1, 500), '==', 0.1, 'a 500 is no different';
cmp_ok delay(1, 429), '==', 1, '429 waits at least a second';
cmp_ok delay(8, 429), '==', 10, '429 does not shrink the backoff';
cmp_ok delay(1, 429, 30), '==', 30, 'Retry-After is honored';
cmp_ok delay(1, 503, 30), '==', 30, 'Retry-After is honored for any code';
cmp_ok delay(1, 429, 300), '==', 60, 'Retry-After is capped';
cmp_ok delay(8, 429, 2), '==', 10, 'Retry-After does not shrink the backoff';
cmp_ok delay(1, 429, 'Wed, 21 Oct 2015 07:28:00 GMT'), '==', 1, 'an HTTP-date Retry-After is ignored';
cmp_ok delay(1, 429, ''), '==', 1, 'an empty Retry-After is ignored';

done_testing();
