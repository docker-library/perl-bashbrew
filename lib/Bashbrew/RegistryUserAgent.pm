package Bashbrew::RegistryUserAgent;
use Mojo::Base -base, -signatures;

use Bashbrew::Digest qw( digest_of digest_parse );
use Bashbrew::Error;
use List::Util qw( max min );
use Mojo::File;
use Mojo::JSON;
use Mojo::Promise;
use Mojo::URL;
use Mojo::UserAgent;
use Mojo::Util;
use bytes (); # only ever used fully qualified (as "bytes::length"), never as a pragma

# https://github.com/tianon/dockerhub-public-proxy
has hubProxy => ''; # "https://dockerhub-public-proxy.example.com"

# whether we should assume the registries we talk to are "insecure" (useful for hitting a localhost registry)
has insecure => undef;

has defaultRetries => 10;

# how many times to fetch something that does not match its digest before giving up (in case it was just a bad transfer)
has verifyTries => 3;

# where "Note: ..." messages go (so they can be silenced or captured)
has notice => sub { sub ($msg) { say {*STDERR} "Note: $msg" } };

has ua => sub {
	my $ua = Mojo::UserAgent->new->max_redirects(10)->connect_timeout(120)->inactivity_timeout(120);
	$ua->transactor->name(join ' ',
		# https://github.com/docker/docker/blob/v1.11.2/dockerversion/useragent.go#L13-L34
		'docker/1.11.2',
		'go/1.6.2',
		'git-commit/v1.11.2',
		'kernel/4.4.11',
		'os/linux',
		'arch/amd64',
		# BOGUS USER AGENTS FOR THE BOGUS USER AGENT THRONE
	);
	return $ua;
};

# https://github.com/docker/distribution/blob/v2.7.1/docs/spec/manifest-v2-2.md#media-types
use constant MEDIA_MANIFEST_LIST => 'application/vnd.docker.distribution.manifest.list.v2+json';
use constant MEDIA_MANIFEST_V2   => 'application/vnd.docker.distribution.manifest.v2+json';
use constant MEDIA_DOCKER_CONFIG => 'application/vnd.docker.container.image.v1+json';
use constant MEDIA_FOREIGN_LAYER => 'application/vnd.docker.image.rootfs.foreign.diff.tar.gzip';
# https://github.com/opencontainers/image-spec/blob/v1.0.2/media-types.md
use constant MEDIA_OCI_INDEX_V1    => 'application/vnd.oci.image.index.v1+json';
use constant MEDIA_OCI_MANIFEST_V1 => 'application/vnd.oci.image.manifest.v1+json';
use constant MEDIA_OCI_CONFIG_V1   => 'application/vnd.oci.image.config.v1+json';

sub is_media_image_manifest ($mediaType) {
	return $mediaType eq MEDIA_OCI_MANIFEST_V1 || $mediaType eq MEDIA_MANIFEST_V2;
}
sub is_media_image_list ($mediaType) {
	return $mediaType eq MEDIA_OCI_INDEX_V1 || $mediaType eq MEDIA_MANIFEST_LIST;
}

my %knownManifestMediaTypes = map { $_ => 1 } (
	MEDIA_MANIFEST_LIST,
	MEDIA_MANIFEST_V2,
	MEDIA_OCI_INDEX_V1,
	MEDIA_OCI_MANIFEST_V1,
);

# input: decoded JSON of a manifest or index (a hashref), and optionally the "Content-Type" header of the response it came from
# output: the matching MEDIA_* constant -- dies if it can't tell (or if it's something we don't support, like a schema1 manifest)
# order of preference:
# - the "mediaType" field in the body (it's part of the digested content, so it can't be wrong in transit)
# - a "Content-Type" we recognize (registries are sloppy about this one, so anything generic is ignored)
# - guessing based on what the object looks like (and what its children look like, for Docker vs OCI)
sub detect_media_type ($manifest, $contentType = undef) {
	die 'not a JSON object' unless 'HASH' eq ref $manifest;
	die 'unsupported schemaVersion: ' . ($manifest->{schemaVersion} // '(missing)') unless ($manifest->{schemaVersion} // '') eq '2';

	if (defined(my $mediaType = $manifest->{mediaType})) {
		die "unknown mediaType: $mediaType" if ref $mediaType || !$knownManifestMediaTypes{$mediaType};
		return $mediaType;
	}

	if (defined $contentType and $contentType =~ m{ ^ \s* ([^\s;]+) }x) {
		my $type = lc $1;
		return $type if $knownManifestMediaTypes{$type};
	}

	my $isIndex = 'ARRAY' eq ref($manifest->{manifests} // '');
	my $isImage = 'HASH' eq ref($manifest->{config} // '') || 'ARRAY' eq ref($manifest->{layers} // '');
	die 'unable to determine mediaType (looks like both an index and an image)' if $isIndex && $isImage;

	if ($isIndex) {
		my @children = grep { 'HASH' eq ref $_ } @{ $manifest->{manifests} };
		return MEDIA_MANIFEST_LIST if grep { ($_->{mediaType} // '') =~ m{ ^ application/vnd[.]docker[.] }x } @children;
		return MEDIA_OCI_INDEX_V1; # (including when there are no children to give us any clues)
	}

	if ($isImage) {
		my $configType = 'HASH' eq ref($manifest->{config} // '') ? $manifest->{config}{mediaType} // '' : '';
		return MEDIA_MANIFEST_V2 if $configType eq MEDIA_DOCKER_CONFIG;
		return MEDIA_OCI_MANIFEST_V1 if $configType eq MEDIA_OCI_CONFIG_V1;
		my @layers = 'ARRAY' eq ref($manifest->{layers} // '') ? grep { 'HASH' eq ref $_ } @{ $manifest->{layers} } : ();
		return MEDIA_MANIFEST_V2 if grep { ($_->{mediaType} // '') =~ m{ ^ application/vnd[.]docker[.] }x } @layers;
		return MEDIA_OCI_MANIFEST_V1;
	}

	die 'unable to determine mediaType (does not look like an index or an image)';
}

# this is "normally" handled for us by https://github.com/tianon/dockerhub-public-proxy but is necessary for alternative registries
my $acceptHeader = [
	MEDIA_MANIFEST_LIST,
	MEDIA_MANIFEST_V2,
	MEDIA_OCI_INDEX_V1,
	MEDIA_OCI_MANIFEST_V1,
	'*/*', # Docker Hub doesn't (currently, as of 2022-10-20) support this catch-all, but other registries do
];

# input: HTTP response code
# output: whether it's worth trying the same request again (only for things that could plausibly go away on their own; a "403 Forbidden" will still be forbidden in 100ms)
sub is_retryable_code ($code) {
	$code //= 0;
	return $code == 408 || $code == 429 || $code >= 500;
}

# input: how many times this request has failed so far (1 for the first failure, etc), the HTTP response code (if any), and the "Retry-After" header (if any)
# output: how many seconds to wait before trying again (exponential backoff, longer in the face of "429 Too Many Requests" or an explicit "Retry-After")
sub retry_delay ($failures, $code = 0, $retryAfter = undef) {
	my $delay = min(10, 0.1 * 2 ** ($failures - 1));
	$delay = max($delay, 1) if $code == 429;
	# (the HTTP-date form of "Retry-After" is rare enough from registries that we don't bother)
	$delay = max($delay, min($retryAfter, 60)) if defined $retryAfter and $retryAfter =~ m{ ^ [0-9]+ \z }x;
	return $delay;
}

# input: the "tries" remaining *before* this attempt (so "1" means "try once and give up")
# output: a promise for the transaction (retried as appropriate), or a rejection with a Bashbrew::Error if we ran out of tries to connect
sub _retry_simple_req_p ($self, $tries, $method, @args) {
	--$tries;

	my $methodP = lc($method) . '_p';
	my $prom = $self->ua->$methodP(@args);
	if ($tries < 1) {
		return $prom->catch(sub ($err) { die Bashbrew::Error->wrap($err, "$method $args[0]") });
	}

	my $failures = $self->defaultRetries - $tries;
	my $retry = sub ($why, $delay) {
		$self->notice->("retrying a request ($args[0] -> $why); $tries tries remain");
		return Mojo::Promise->timer($delay)->then(sub { return $self->_retry_simple_req_p($tries, $method, @args) });
	};
	return $prom->then(sub ($tx) {
		my $code = $tx->res->code;
		return $tx unless is_retryable_code($code);
		return $retry->($code, retry_delay($failures, $code, $tx->res->headers->header('Retry-After')));
	}, sub ($err) {
		# no response at all (connect timeout, DNS failure, connection reset, etc), which "Mojo::UserAgent" reports as a rejection instead of a transaction with an error
		return $retry->($err, retry_delay($failures));
	});
}

sub retry_simple_req_p ($self, $method, @args) {
	return $self->_retry_simple_req_p($self->defaultRetries, $method, @args);
}

sub ref_url ($self, $ref, $urlType = undef, $direct = 0) {
	my $obj = $ref->obj(undef);
	die "ref '$ref' missing tag or digest" if $urlType && !defined $obj;
	return (
		(!$direct && !$ref->docker_host && $self->hubProxy)
		? $self->hubProxy
		: ($self->insecure ? 'http' : 'https') . '://' . $ref->registry_host
	) . '/v2/' . $ref->canonical_repo . ($urlType ? '/' . $urlType . '/' . $obj : '');
}

# input: ref (for error messages), the digest the content is supposed to have, and the content
# output: undef if the content matches, otherwise the (different) digest the content actually has
sub _digest_mismatch ($ref, $digest, $bytes) {
	my ($algorithm) = eval { digest_parse($digest) };
	die Bashbrew::Error->tag("cannot verify '$ref' against '$digest': $@") unless defined $algorithm;
	my $actual = digest_of($algorithm, $bytes);
	return $actual eq $digest ? undef : $actual;
}

# the key for caching things we know exist in a repository (which is independent of whatever tag we happened to use to find them)
sub _exists_cache_key ($ref, $digest) {
	return $ref->clone->tag(undef)->digest($digest)->to_canonical_string;
}

# resolves to undef if the manifest does not exist (or is not accessible), otherwise a hashref of the *verified* manifest: digest, manifest (decoded JSON), mediaType, size, and verbatim (the exact bytes)
sub get_manifest_p ($self, $ref, $verifyTries = $self->verifyTries) {
	state %cache;
	if ($ref->digest && $cache{$ref->digest}) {
		return Mojo::Promise->resolve($cache{$ref->digest});
	}

	return $self->retry_simple_req_p(GET => $self->ref_url($ref, 'manifests'), { Accept => $acceptHeader })->then(sub ($tx) {
		return if $tx->res->code == 404 || $tx->res->code == 401;
		die "unexpected response code fetching '$ref': " . $tx->res->code . ' -- ' . $tx->res->message unless $tx->res->code == 200;

		my $verbatim = $tx->res->body;

		# the digest this is supposed to have: the one we asked for, or else the one the registry claims (and if neither, we have to trust what we got, so we just calculate it)
		my $digest = $ref->digest // $tx->res->headers->header('Docker-Content-Digest') // digest_of('sha256', $verbatim);
		if (my $actual = _digest_mismatch($ref, $digest, $verbatim)) {
			return $self->get_manifest_p($ref, $verifyTries - 1) if $verifyTries > 1; # maybe it was just a bad transfer
			die Bashbrew::Error->tag("digest mismatch fetching '$ref': expected '$digest', got '$actual'");
		}

		my $manifest = $tx->res->json;
		die Bashbrew::Error->tag("'$ref' has bad or missing JSON") unless 'HASH' eq ref $manifest;
		my $mediaType = eval { detect_media_type($manifest, scalar $tx->res->headers->content_type) };
		die Bashbrew::Error->tag("unsupported manifest '$ref': $@") unless defined $mediaType;

		return $cache{$digest} = {
			digest => $digest,
			manifest => $manifest,
			mediaType => $mediaType,
			size => bytes::length($verbatim), # not "Content-Length" (which is not reliably the size of the decoded body)
			verbatim => $verbatim,
		};
	});
}

# resolves to undef if the blob does not exist, otherwise the decoded JSON of the (verified) blob
sub get_blob_p ($self, $ref, $verifyTries = $self->verifyTries) {
	die "missing blob digest for '$ref'" unless $ref->digest;

	state %cache;
	return Mojo::Promise->resolve($cache{$ref->digest}) if $cache{$ref->digest};

	return $self->retry_simple_req_p(GET => $self->ref_url($ref, 'blobs'))->then(sub ($tx) {
		return if $tx->res->code == 404;
		die "unexpected response code fetching blob from '$ref': " . $tx->res->code . ' -- ' . $tx->res->message unless $tx->res->code == 200;

		if (my $actual = _digest_mismatch($ref, $ref->digest, $tx->res->body)) {
			return $self->get_blob_p($ref, $verifyTries - 1) if $verifyTries > 1; # maybe it was just a bad transfer
			die Bashbrew::Error->tag("digest mismatch fetching blob '$ref': expected '" . $ref->digest . "', got '$actual'");
		}

		return $cache{$ref->digest} = $tx->res->json;
	});
}

sub head_manifest_p ($self, $ref) {
	state %cache;
	if ($ref->digest) {
		my $cacheKey = _exists_cache_key($ref, $ref->digest);
		return Mojo::Promise->resolve($cache{$cacheKey}) if $cache{$cacheKey};
	}

	return $self->retry_simple_req_p(HEAD => $self->ref_url($ref, 'manifests'), { Accept => $acceptHeader })->then(sub ($tx) {
		return undef if $tx->res->code == 404 || $tx->res->code == 401;
		die "unexpected response code HEADing manifest '$ref': " . $tx->res->code . ' -- ' . $tx->res->message unless $tx->res->code == 200;
		my $digest = $tx->res->headers->header('Docker-Content-Digest');
		die "missing digest from HEADing manifest '$ref'" unless $digest;
		eval { digest_parse($digest); 1 } or die Bashbrew::Error->tag("invalid digest from HEADing manifest '$ref': $@");
		return $cache{_exists_cache_key($ref, $digest)} = $digest;
	});
}

sub head_blob_p ($self, $ref) {
	die "missing blob digest for HEAD '$ref'" unless $ref->digest;

	my $cacheKey = _exists_cache_key($ref, $ref->digest);
	state %cache;
	return Mojo::Promise->resolve($cache{$cacheKey}) if $cache{$cacheKey};

	return $self->retry_simple_req_p(HEAD => $self->ref_url($ref, 'blobs'))->then(sub ($tx) {
		return 0 if $tx->res->code == 404 || $tx->res->code == 401;
		die "unexpected response code HEADing blob '$ref': " . $tx->res->code . ' -- ' . $tx->res->message unless $tx->res->code == 200;
		return $cache{$cacheKey} = 1;
	});
}

# parse "~/.docker/config.json" given a ref and return the "user:pass" credential string for the registry it points to
# (a problem here is never going to fix itself halfway through a run, so these are all "fatal")
sub get_creds ($self, $ref) {
	die Bashbrew::Error->fatal('missing DOCKER_CONFIG or HOME environment variable') unless $ENV{DOCKER_CONFIG} or $ENV{HOME};

	my $configFile = ($ENV{DOCKER_CONFIG} || ($ENV{HOME} . '/.docker')) . '/config.json';
	my $config = eval { Mojo::File->new($configFile)->slurp };
	die Bashbrew::Error->fatal('missing or empty ".docker/config.json" file' . ($@ ? " ($@)" : '')) unless $config;

	my $json = eval { Mojo::JSON::decode_json($config) };
	die Bashbrew::Error->fatal('invalid ".docker/config.json" file') unless $json && $json->{auths};

	my @registryHosts = ( $ref->registry_host );
	push @registryHosts, 'index.docker.io', 'docker.io' if !$ref->docker_host; # https://github.com/moby/moby/blob/fc01c2b481097a6057bec3cd1ab2d7b4488c50c4/registry/config.go#L397-L404

	for my $registry (keys %{ $json->{auths} }) {
		next unless $json->{auths}{$registry};

		my $auth = $json->{auths}{$registry}{auth};
		next unless $auth;

		# https://github.com/moby/moby/blob/34b56728ed7101c6b3cc0405f5fd6351073a8253/registry/auth.go#L202-L235
		$registry =~ s! ^ https?:// | / .+ $ !!gx;

		for my $registryHost (@registryHosts) {
			if ($registry eq $registryHost) {
				$auth = Mojo::Util::b64_decode($auth);
				return $auth if $auth && $auth =~ m!:!;
			}
		}
	}

	die Bashbrew::Error->fatal('failed to find credentials for "' . $ref->canonical_host . '" in ".docker/config.json" file');
}

sub authenticated_registry_req_p ($self, $method, $ref, $scope, $url, $contentType = undef, $payload = undef, $tries = $self->defaultRetries) {
	--$tries;
	my $lastTry = $tries < 1;
	my $failures = $self->defaultRetries - $tries;

	my %headers = ($contentType ? ('Content-Type' => $contentType) : ());

	state %tokens; # registry host => scope => token
	if (my $token = $tokens{$ref->registry_host}{$scope}) {
		$headers{Authorization} = "Bearer $token";
	}

	my $methodP = lc($method) . '_p';
	my $fullUrl = $self->ref_url($ref->clone->digest(undef)->tag(undef), undef, 1) . '/' . $url;
	my $retry = sub ($why, $delay) {
		$self->notice->("retrying a request ($fullUrl -> $why); $tries tries remain");
		return Mojo::Promise->timer($delay)->then(sub { return $self->authenticated_registry_req_p($method, $ref, $scope, $url, $contentType, $payload, $tries) });
	};
	return $self->ua->$methodP($fullUrl, \%headers, ($payload ? $payload : ()))->then(sub ($tx) {
		if (!$lastTry && $tx->res->code == 401) {
			# "Unauthorized" -- we must need to go fetch a token for this registry request (so let's go do that, then retry the original registry request)
			my $auth = $tx->res->headers->www_authenticate // '';
			die "unexpected WWW-Authenticate header ('$url'): $auth" unless $auth =~ m{ ^ Bearer \s+ (\S.*) $ }x;
			my $realm = $1;
			my $authUrl = Mojo::URL->new;
			while ($realm =~ m{
				# key="val",
				([^=]+)
				=
				"([^"]+)"
				,?
			}xg) {
				my ($key, $val) = ($1, $2);
				next if $key eq 'error' and $val eq 'invalid_token'; # just ignore the error if it's "invalid_token" because it likely means our token expired mid-push so we just need to renew
				die "WWW-Authenticate header error ('$url'): $val ($auth)" if $key eq 'error';
				if ($key eq 'realm') {
					$authUrl->base(Mojo::URL->new($val));
				}
				else {
					$authUrl->query->append($key => $_) for split / /, $val; # Docker's auth server expects "scope=xxx&scope=yyy" instead of "scope=xxx%20yyy"
				}
			}
			$authUrl = $authUrl->to_abs;
			$self->notice->("grabbing auth token from $authUrl (for $fullUrl; $tries tries remain)");
			return $self->_retry_simple_req_p($tries, GET => $authUrl->userinfo($self->get_creds($ref))->to_unsafe_string)->then(sub ($tx) {
				if (my $error = $tx->error) {
					my $message = "registry authentication error ('$url'): " . ($error->{code} ? $error->{code} . ' -- ' : '') . $error->{message};
					# the registry rejecting our credentials is not going to fix itself halfway through a run
					die Bashbrew::Error->fatal($message) if $tx->res->code == 401 || $tx->res->code == 403;
					die $message;
				}

				my $json = $tx->res->json;
				my $token = 'HASH' eq ref $json ? $json->{token} // $json->{access_token} : undef; # https://distribution.github.io/distribution/spec/auth/token/#token-response-fields
				die "registry authentication error ('$url'): missing token in response" unless $token;
				$tokens{$ref->registry_host}{$scope} = $token;
				return $self->authenticated_registry_req_p($method, $ref, $scope, $url, $contentType, $payload, $tries);
			});
		}

		if (!$lastTry && is_retryable_code($tx->res->code)) {
			return $retry->($tx->res->code, retry_delay($failures, $tx->res->code, $tx->res->headers->header('Retry-After')));
		}

		if (my $error = $tx->error) {
			$tx->req->headers->authorization('REDACTED') if $tx->req->headers->authorization;
			die "registry request error ('$url'): " . ($error->{code} ? $error->{code} . ' -- ' : '') . $error->{message} . "\n\nREQUEST:\n" . $tx->req->headers->to_string . "\n\n" . $tx->req->body . "\n\nRESPONSE:\n" . $tx->res->to_string . "\n";
		}
		die "unexpected response code ('$url'): " . $tx->res->code . ' -- ' . $tx->res->message if $tx->res->code < 200 || $tx->res->code > 299;

		return $tx;
	}, sub ($err) {
		# no response at all (connect timeout, DNS failure, connection reset, etc), which "Mojo::UserAgent" reports as a rejection instead of a transaction with an error
		return $retry->($err, retry_delay($failures)) unless $lastTry;
		die Bashbrew::Error->tag("registry request error ('$url'): $err");
	});
}

1;
