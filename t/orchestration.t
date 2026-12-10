use Mojo::Base -strict, -signatures;

use Test::More;

# these tests run the real "Bashbrew::PutMultiarch" against a fake in-memory registry (and a fake "bashbrew"), so they cover the whole flow (what gets mounted, pushed, and skipped, in what order, and what happens when things go wrong) without any network

{
	package FakeUA;
	use Mojo::Base -base, -signatures;

	use Bashbrew::Digest qw( digest_of );
	use Bashbrew::RegistryUserAgent;
	use Mojo::JSON qw( decode_json encode_json );
	use Mojo::Promise;
	use Mojo::Transaction::HTTP;
	use bytes ();

	use constant {
		LIST => Bashbrew::RegistryUserAgent::MEDIA_MANIFEST_LIST,
		V2 => Bashbrew::RegistryUserAgent::MEDIA_MANIFEST_V2,
		INDEX => Bashbrew::RegistryUserAgent::MEDIA_OCI_INDEX_V1,
		OCI => Bashbrew::RegistryUserAgent::MEDIA_OCI_MANIFEST_V1,
	};

	# "host/repo" => { manifests => { digest => { verbatim, mediaType } }, tags => { tag => digest }, blobs => { digest => bytes } }
	has repos => sub { {} };

	# everything that happened, in order (as strings like "GET manifest registry.test/amd64/foo:latest")
	has log => sub { [] };

	# sub ($op, $ref, $detail) that returns an error to fail with (or undef to carry on), where $op is "get_manifest", "get_blob", "head_manifest", "head_blob", or the HTTP method for authenticated requests
	has fail => sub { sub { undef } };

	# what "Docker-Content-Digest" to claim for a manifest PUT: undef for the real one, a string for something else, or 0 for none at all
	has putDigest => undef;

	sub _key ($ref) { return $ref->host . '/' . $ref->repo }

	sub repo ($self, $key) {
		return $self->repos->{$key} //= { manifests => {}, tags => {}, blobs => {} };
	}

	sub add_blob ($self, $key, $bytes) {
		my $digest = digest_of('sha256', $bytes);
		$self->repo($key)->{blobs}{$digest} = $bytes;
		return $digest;
	}

	sub add_manifest ($self, $key, $bytes, $mediaType, $tag = undef) {
		my $digest = digest_of('sha256', $bytes);
		my $repo = $self->repo($key);
		$repo->{manifests}{$digest} = { verbatim => $bytes, mediaType => $mediaType };
		$repo->{tags}{$tag} = $digest if defined $tag;
		return ($digest, bytes::length($bytes));
	}

	# an image with one config blob and one layer blob (unique per $nonce)
	sub add_image ($self, $key, $tag, $nonce, %opt) {
		my $mediaType = $opt{mediaType} // V2;
		my $configDigest = $self->add_blob($key, encode_json({ nonce => $nonce, %{ $opt{config} // {} } }));
		my $layerDigest = $self->add_blob($key, "layer $nonce");
		my $manifest = encode_json({
			schemaVersion => 2,
			mediaType => $mediaType,
			config => { mediaType => 'application/vnd.docker.container.image.v1+json', size => 10, digest => $configDigest },
			layers => [ { mediaType => 'application/vnd.docker.image.rootfs.diff.tar.gzip', size => 10, digest => $layerDigest } ],
		});
		return $self->add_manifest($key, $manifest, $mediaType, $tag);
	}

	# an index of descriptors (hashrefs with digest, size, and maybe platform)
	sub add_index ($self, $key, $tag, @children) {
		my $manifest = encode_json({
			schemaVersion => 2,
			mediaType => LIST,
			manifests => [ map { { mediaType => V2, %$_ } } @children ],
		});
		return $self->add_manifest($key, $manifest, LIST, $tag);
	}

	sub _lookup ($self, $ref) {
		my $repo = $self->repos->{_key($ref)} or return;
		my $digest = $ref->digest // $repo->{tags}{ $ref->tag // 'latest' } or return;
		my $manifest = $repo->{manifests}{$digest} or return;
		return ($digest, $manifest);
	}

	sub _failure ($self, $op, $ref, $detail = '') {
		push @{ $self->log }, "$op $ref" . ($detail ? " $detail" : '');
		return $self->fail->($op, "$ref", $detail);
	}

	sub get_manifest_p ($self, $ref) {
		if (my $err = $self->_failure(get_manifest => $ref)) { return Mojo::Promise->reject($err) }
		my ($digest, $stored) = $self->_lookup($ref) or return Mojo::Promise->resolve;
		my $manifest = decode_json($stored->{verbatim});
		return Mojo::Promise->resolve({
			digest => $digest,
			manifest => $manifest,
			mediaType => Bashbrew::RegistryUserAgent::detect_media_type($manifest, $stored->{mediaType}),
			size => bytes::length($stored->{verbatim}),
			verbatim => $stored->{verbatim},
		});
	}

	sub get_blob_p ($self, $ref) {
		if (my $err = $self->_failure(get_blob => $ref)) { return Mojo::Promise->reject($err) }
		my $blob = ($self->repos->{_key($ref)} // {})->{blobs}{ $ref->digest } or return Mojo::Promise->resolve;
		return Mojo::Promise->resolve(decode_json($blob));
	}

	sub head_manifest_p ($self, $ref) {
		if (my $err = $self->_failure(head_manifest => $ref)) { return Mojo::Promise->reject($err) }
		my ($digest) = $self->_lookup($ref);
		return Mojo::Promise->resolve($digest);
	}

	sub head_blob_p ($self, $ref) {
		if (my $err = $self->_failure(head_blob => $ref)) { return Mojo::Promise->reject($err) }
		return Mojo::Promise->resolve(exists(($self->repos->{_key($ref)} // {})->{blobs}{ $ref->digest }) ? 1 : 0);
	}

	sub authenticated_registry_req_p ($self, $method, $ref, $scope, $url, $contentType = undef, $payload = undef) {
		if (my $err = $self->_failure($method => $ref, $url)) { return Mojo::Promise->reject($err) }

		my $repo = $self->repo(_key($ref));
		my $tx = Mojo::Transaction::HTTP->new;
		$tx->res->code(201);

		if ($method eq 'POST' and $url =~ m{ ^ blobs/uploads/\?mount=([^&]+)&from=(.+) $ }x) {
			my ($digest, $from) = ($1, $2);
			my $source = $self->repos->{ $ref->host . '/' . $from } or return Mojo::Promise->reject("mount: no such repository: $from");
			my $blob = $source->{blobs}{$digest} // return Mojo::Promise->reject("mount: no such blob in $from: $digest");
			$repo->{blobs}{$digest} = $blob;
			return Mojo::Promise->resolve($tx);
		}

		if ($method eq 'PUT' and $url =~ m{ ^ manifests/(.+) $ }x) {
			my $what = $1;
			my $manifest = decode_json($payload);
			# like a real registry, refuse manifests that refer to things that are not there yet
			my @needed = (
				($manifest->{config} ? ($manifest->{config}{digest}) : ()),
				(map { $_->{digest} } @{ $manifest->{layers} // [] }),
			);
			for my $digest (@needed) {
				return Mojo::Promise->reject("registry request error ('$url'): 400 -- blob unknown: $digest") unless $repo->{blobs}{$digest};
			}
			for my $child (@{ $manifest->{manifests} // [] }) {
				return Mojo::Promise->reject("registry request error ('$url'): 400 -- manifest unknown: $child->{digest}") unless $repo->{manifests}{ $child->{digest} };
			}
			my ($digest) = $self->add_manifest(_key($ref), $payload, $contentType, $what =~ m{ ^ sha256: }x ? undef : $what);
			my $claimed = defined $self->putDigest ? $self->putDigest : $digest;
			$tx->res->headers->header('Docker-Content-Digest' => $claimed) if $claimed;
			return Mojo::Promise->resolve($tx);
		}

		return Mojo::Promise->reject("unexpected request: $method $url");
	}

	# everything that wrote something
	sub writes ($self) { return grep { m{ ^ (?: POST | PUT ) }x } @{ $self->log } }
}

use Bashbrew::Digest qw( digest_of );
use Bashbrew::Error;
use Bashbrew::PutMultiarch;
use Bashbrew::RegistryUserAgent;
use Mojo::JSON qw( decode_json );

use constant {
	LIST => Bashbrew::RegistryUserAgent::MEDIA_MANIFEST_LIST,
	V2 => Bashbrew::RegistryUserAgent::MEDIA_MANIFEST_V2,
	INDEX => Bashbrew::RegistryUserAgent::MEDIA_OCI_INDEX_V1,
	OCI => Bashbrew::RegistryUserAgent::MEDIA_OCI_MANIFEST_V1,
};

# a fake "bashbrew" that knows about { repo => { tag => { arch => namespace } } }
sub fake_bashbrew ($library) {
	return sub (@args) {
		my $command = shift @args;
		if ($command eq 'list') {
			my $repo = $args[0];
			die "failed to run 'bashbrew': fake explosion" if $repo eq 'explodes';
			return join "\n", map { "$repo:$_" } sort keys %{ $library->{$repo} // {} };
		}
		if ($command eq 'cat') {
			my ($repo, $tag) = split /:/, $args[-1];
			die "failed to run 'bashbrew': fake explosion" if $repo eq 'explodes';
			my $arches = ($library->{$repo} // {})->{$tag} // {};
			return join "\n", map { "$_=$arches->{$_}" } reverse sort keys %$arches; # (deliberately not sorted, so the code has to sort)
		}
		die "unexpected bashbrew command: $command @args";
	};
}

# input: library (see "fake_bashbrew"), plus options for Bashbrew::PutMultiarch and "ua"
# output: hashref with "ua", "put", "out" and "err" (arrayrefs of lines), and "run" (a sub that runs images and returns the summary)
sub setup ($library, %opt) {
	my $ua = delete $opt{ua} // FakeUA->new;
	my (@out, @err);
	my $put = Bashbrew::PutMultiarch->new(
		ua => $ua,
		runBashbrew => fake_bashbrew($library),
		out => sub ($line) { push @out, $line },
		err => sub ($line) { push @err, $line },
		concurrency => 1, # (so the order is predictable)
		%opt,
	);
	my $self = { ua => $ua, put => $put, out => \@out, err => \@err };
	$self->{run} = sub (@images) {
		my $summary;
		$put->run_p(@images)->then(sub { $summary = shift })->wait;
		return $summary;
	};
	return $self;
}

# two single-architecture repositories (amd64 and arm64v8) with the same tag, and the matching library entry
sub simple_library ($ua, $repo, $tag = 'latest', %opt) {
	my @arches = @{ $opt{arches} // [ 'amd64', 'arm64v8' ] };
	for my $arch (@arches) {
		$ua->add_image("registry.test/$arch/$repo", $tag, "$repo-$tag-$arch", %{ $opt{image} // {} });
	}
	return { $repo => { $tag => { map { $_ => "registry.test/$_" } @arches } } };
}

sub digest_from ($lines, $prefix) {
	my ($line) = grep { index($_, $prefix) == 0 } @$lines;
	return $line && $line =~ m{ \( (sha256:[0-9a-f]{64}) \) $ }x ? $1 : undef;
}

# the basic flow: two architectures into one index
my ($pushedDigest, $pushedIndex);
{
	my $ua = FakeUA->new;
	my $library = simple_library($ua, 'foo');
	my $t = setup($library, ua => $ua);

	my $summary = $t->{run}->('registry.test/library/foo:latest');
	is_deeply $t->{err}, [], 'basic: no errors';
	is scalar(@{ $t->{out} }), 1, 'basic: one line of output';
	like $t->{out}[0], qr/^Pushed registry\.test\/library\/foo:latest \(sha256:[0-9a-f]{64}\)$/, 'basic: right output';
	is $summary->{pushed}, 1, 'basic: one pushed';
	is $t->{put}->exit_code($summary), 0, 'basic: exit code 0';
	is_deeply [ $t->{put}->summary_lines($summary) ], [ 'Summary: 1 pushed, 0 skipped, 0 failed' ], 'basic: summary';

	my $target = $ua->repos->{'registry.test/library/foo'};
	my $digest = $target->{tags}{latest};
	ok $digest, 'basic: the tag exists';
	is digest_from($t->{out}, 'Pushed '), $digest, 'basic: the digest we said we pushed is the one the registry has';
	my $index = decode_json($target->{manifests}{$digest}{verbatim});
	is $index->{mediaType}, LIST, 'basic: Docker images means a Docker manifest list';
	is $target->{manifests}{$digest}{mediaType}, LIST, 'basic: pushed with the right Content-Type';
	is_deeply [ map { $_->{platform} } @{ $index->{manifests} } ], [
		{ os => 'linux', architecture => 'amd64' },
		{ os => 'linux', architecture => 'arm64', variant => 'v8' },
	], 'basic: right platforms, in architecture order';
	is_deeply [ map { $_->{digest} } @{ $index->{manifests} } ], [
		(grep { 1 } values %{ $ua->repos->{'registry.test/amd64/foo'}{tags} }),
		(grep { 1 } values %{ $ua->repos->{'registry.test/arm64v8/foo'}{tags} }),
	], 'basic: pointing at the right images';
	is scalar(keys %{ $target->{manifests} }), 3, 'basic: both images and the index were pushed to the target';
	is scalar(keys %{ $target->{blobs} }), 4, 'basic: all the blobs were mounted into the target';

	# order: mount all the blobs, then push the images, then (finally) the index
	my @log = @{ $ua->log };
	my @posts = grep { $log[$_] =~ m{^POST } } 0 .. $#log;
	my @images = grep { $log[$_] =~ m{^PUT .* manifests/sha256:} } 0 .. $#log;
	my @tags = grep { $log[$_] =~ m{^PUT .* manifests/latest$} } 0 .. $#log;
	is scalar(@posts), 4, 'basic: four blob mounts';
	is scalar(@images), 2, 'basic: two image pushes';
	is scalar(@tags), 1, 'basic: one tag push';
	ok $posts[-1] < $images[0], 'basic: blobs are mounted before the images';
	ok $images[-1] < $tags[0], 'basic: images are pushed before the index';

	# a second run has nothing to do
	$ua->log([]);
	$t = setup($library, ua => $ua);
	$summary = $t->{run}->('registry.test/library/foo:latest');
	is_deeply $t->{out}, [ "Skipping registry.test/library/foo:latest ($digest)" ], 'rerun: skipped';
	is_deeply [ $ua->writes ], [], 'rerun: nothing was written';
	is $summary->{skipped}, 1, 'rerun: one skipped';
	is $t->{put}->exit_code($summary), 0, 'rerun: exit code 0';

	# if the images are already in the target but the tag is not, only the tag is pushed
	delete $target->{tags}{latest};
	$ua->log([]);
	$t = setup($library, ua => $ua);
	$summary = $t->{run}->('registry.test/library/foo:latest');
	is_deeply $t->{out}, [ "Pushed registry.test/library/foo:latest ($digest)" ], 'tag only: pushed';
	is_deeply [ $ua->writes ], [ "PUT registry.test/library/foo:latest manifests/latest" ], 'tag only: nothing else was written';

	($pushedDigest, $pushedIndex) = ($digest, $target->{manifests}{$digest}{verbatim});
}

# dry run: same digest, no writes
{
	my $ua = FakeUA->new;
	my $t = setup(simple_library($ua, 'foo'), ua => $ua, dryRun => 1);
	my $summary = $t->{run}->('registry.test/library/foo:latest');
	is_deeply $t->{out}, [ "Would push registry.test/library/foo:latest ($pushedDigest)" ], 'dry run: says what it would push (and the digest matches a real push)';
	is_deeply [ $ua->writes ], [], 'dry run: nothing was written';
	is $summary->{wouldPush}, 1, 'dry run: one would-push';
	is_deeply [ $t->{put}->summary_lines($summary) ], [ 'Summary: 0 pushed, 0 skipped, 1 would push, 0 failed' ], 'dry run: summary';
	is $t->{put}->exit_code($summary), 0, 'dry run: exit code 0';

	# ... and a dry run of something already pushed says nothing (so the output stays clean)
	$ua->repo('registry.test/library/foo')->{tags}{latest} = $pushedDigest;
	$ua->repo('registry.test/library/foo')->{manifests}{$pushedDigest} = { verbatim => $pushedIndex, mediaType => LIST };
	$t = setup(simple_library($ua, 'foo'), ua => $ua, dryRun => 1);
	$summary = $t->{run}->('registry.test/library/foo:latest');
	is_deeply $t->{out}, [], 'dry run (up to date): no output';
	is $summary->{skipped}, 1, 'dry run (up to date): counted as skipped';
}

# OCI images mean an OCI index
{
	my $ua = FakeUA->new;
	my $t = setup(simple_library($ua, 'oci', 'latest', image => { mediaType => OCI }), ua => $ua);
	$t->{run}->('registry.test/library/oci:latest');
	my $target = $ua->repos->{'registry.test/library/oci'};
	my $index = decode_json($target->{manifests}{ $target->{tags}{latest} }{verbatim});
	is $index->{mediaType}, INDEX, 'OCI: OCI images means an OCI index';
	is $target->{manifests}{ $target->{tags}{latest} }{mediaType}, INDEX, 'OCI: pushed with the right Content-Type';
}

# architectures that are missing (or have nothing usable for us) are left out of the index, but everything else carries on
{
	my $ua = FakeUA->new;
	my $library = simple_library($ua, 'partial', 'latest', arches => [ 'amd64', 'arm64v8', 's390x' ]);
	delete $ua->repos->{'registry.test/arm64v8/partial'}{tags}{latest}; # (not built yet)
	# s390x has an index, but it only has an image for the wrong platform
	my $wrongDigest = $ua->repos->{'registry.test/s390x/partial'}{tags}{latest};
	$ua->add_index('registry.test/s390x/partial', 'latest', { digest => $wrongDigest, size => 10, platform => { os => 'linux', architecture => 'amd64' } });
	my $t = setup($library, ua => $ua);
	my $summary = $t->{run}->('registry.test/library/partial:latest');
	is_deeply $t->{err}, [], 'partial: no errors';
	is $summary->{pushed}, 1, 'partial: pushed anyway';
	my $target = $ua->repos->{'registry.test/library/partial'};
	my $index = decode_json($target->{manifests}{ $target->{tags}{latest} }{verbatim});
	is_deeply [ map { $_->{platform}{architecture} } @{ $index->{manifests} } ], [ 'amd64' ], 'partial: only the architecture that has something usable is in the index';
}

# nothing to do is not a problem
{
	my $t = setup({ notags => {}, noarches => { latest => {} } });
	my $summary = $t->{run}->('registry.test/library/notags', 'registry.test/library/noarches:latest', 'registry.test/library/noarches');
	is_deeply $t->{out}, [], 'nothing to do: no output';
	is_deeply $t->{err}, [], 'nothing to do: no errors';
	is_deeply $t->{ua}->log, [], 'nothing to do: no registry requests';
	is $t->{put}->exit_code($summary), 0, 'nothing to do: exit code 0';
	is_deeply [ $t->{put}->summary_lines($summary) ], [ 'Summary: 0 pushed, 0 skipped, 0 failed' ], 'nothing to do: summary';
}

# an image without a tag is every tag (in order)
{
	my $ua = FakeUA->new;
	my $library = {
		%{ simple_library($ua, 'multi', 'b') },
	};
	$library->{multi}{a} = $library->{multi}{b};
	$ua->repo("registry.test/$_/multi")->{tags}{a} = $ua->repo("registry.test/$_/multi")->{tags}{b} for qw( amd64 arm64v8 );
	my $t = setup($library, ua => $ua);
	my $summary = $t->{run}->('registry.test/library/multi');
	is $summary->{pushed}, 2, 'all tags: both tags pushed';
	is_deeply [ map { s/ \(.*//r } @{ $t->{out} } ], [ 'Pushed registry.test/library/multi:a', 'Pushed registry.test/library/multi:b' ], 'all tags: in order';
}

# Windows images get their "os.version" from the config, and are sorted newest first
{
	my $ua = FakeUA->new;
	my @children;
	for my $version ('10.0.17763.5576', '10.0.20348.2340', '10.0.14393.6796') {
		my ($digest, $size) = $ua->add_image('registry.test/winamd64/win', undef, "win-$version", config => { 'os.version' => $version });
		push @children, { digest => $digest, size => $size, platform => { os => 'windows', architecture => 'amd64' } };
	}
	$ua->add_index('registry.test/winamd64/win', 'latest', @children);
	my $library = { win => { latest => { 'windows-amd64' => 'registry.test/winamd64' } } };
	my $t = setup($library, ua => $ua);
	my $summary = $t->{run}->('registry.test/library/win:latest');
	is_deeply $t->{err}, [], 'Windows: no errors';
	is $summary->{pushed}, 1, 'Windows: pushed';
	my $target = $ua->repos->{'registry.test/library/win'};
	my $index = decode_json($target->{manifests}{ $target->{tags}{latest} }{verbatim});
	is_deeply [ map { $_->{platform} } @{ $index->{manifests} } ], [
		{ os => 'windows', architecture => 'amd64', 'os.version' => '10.0.20348.2340' },
		{ os => 'windows', architecture => 'amd64', 'os.version' => '10.0.17763.5576' },
		{ os => 'windows', architecture => 'amd64', 'os.version' => '10.0.14393.6796' },
	], 'Windows: os.version from the config, newest first';
}

# one tag failing does not stop the others
{
	my $ua = FakeUA->new;
	my $library = { %{ simple_library($ua, 'ok1') }, %{ simple_library($ua, 'bad') }, %{ simple_library($ua, 'ok2') } };
	$ua->fail(sub ($op, $ref, $detail) {
		return Bashbrew::Error->tag("digest mismatch fetching '$ref': expected 'sha256:aaa', got 'sha256:bbb'") if $op eq 'get_manifest' and $ref =~ m{^registry\.test/amd64/bad:};
		return;
	});
	my $t = setup($library, ua => $ua);
	my $summary = $t->{run}->('registry.test/library/ok1:latest', 'registry.test/library/bad:latest', 'registry.test/library/ok2:latest');
	is $summary->{pushed}, 2, 'failure: the others were pushed';
	is scalar(@{ $summary->{failures} }), 1, 'failure: one failure';
	is $summary->{failures}[0]{what}, 'registry.test/library/bad:latest', 'failure: the right one';
	ok !$summary->{abort}, 'failure: not aborted';
	is $t->{put}->exit_code($summary), 1, 'failure: exit code 1';
	is scalar(@{ $t->{err} }), 1, 'failure: one line of errors';
	like $t->{err}[0], qr/^ERROR: registry\.test\/library\/bad:latest: digest mismatch fetching 'registry\.test\/amd64\/bad:latest'/, 'failure: error says what and why';
	ok !$ua->repos->{'registry.test/library/bad'}, 'failure: nothing was written for the failure';
	is_deeply [ $t->{put}->summary_lines($summary) ], [ 'Summary: 2 pushed, 0 skipped, 1 failed', '  failed: registry.test/library/bad:latest' ], 'failure: summary';
}

# so does bad input
{
	my $ua = FakeUA->new;
	my $library = { %{ simple_library($ua, 'ok1') }, explodes => { latest => { amd64 => 'registry.test/amd64' } }, %{ simple_library($ua, 'ok2') } };
	my $t = setup($library, ua => $ua);
	my $summary = $t->{run}->('registry.test/library/ok1:latest', 'bare-name:latest', 'registry.test/library/explodes', 'not a valid reference', 'registry.test/library/ok2:latest');
	is $summary->{pushed}, 2, 'bad input: the good ones were pushed';
	is_deeply [ map { $_->{what} } @{ $summary->{failures} } ], [ 'bare-name:latest', 'registry.test/library/explodes', 'not a valid reference' ], 'bad input: the bad ones failed';
	like $t->{err}[0], qr/^ERROR: bare-name:latest: image 'bare-name:latest' is missing explicit namespace/, 'bad input: namespace error';
	like $t->{err}[1], qr/^ERROR: registry\.test\/library\/explodes: failed to run 'bashbrew': fake explosion/, 'bad input: bashbrew error';
	like $t->{err}[2], qr/^ERROR: not a valid reference: /, 'bad input: reference error';
	is $t->{put}->exit_code($summary), 1, 'bad input: exit code 1';
}

# missing or mismatched arch namespaces are failures too
{
	my $ua = FakeUA->new;
	my $library = {
		nons => { latest => { amd64 => '' } },
		othersreg => { latest => { amd64 => 'other.example.com/amd64' } },
	};
	my $t = setup($library, ua => $ua);
	my $summary = $t->{run}->('registry.test/library/nons:latest', 'registry.test/library/othersreg:latest');
	is scalar(@{ $summary->{failures} }), 2, 'namespaces: both failed';
	like $t->{err}[0], qr/missing arch namespace for 'amd64'/, 'namespaces: missing';
	like $t->{err}[1], qr/registry does not match/, 'namespaces: mismatched registry';
	is_deeply $ua->log, [], 'namespaces: no registry requests';
}

# a fatal error stops us from starting anything new
{
	my $ua = FakeUA->new;
	my $library = { %{ simple_library($ua, 'a') }, %{ simple_library($ua, 'b') }, %{ simple_library($ua, 'c') } };
	$ua->fail(sub ($op, $ref, $detail) {
		return Bashbrew::Error->fatal('registry authentication error: 401 -- unauthorized') if $op eq 'PUT' and $ref =~ m{/library/a:};
		return;
	});
	my $t = setup($library, ua => $ua);
	my $summary = $t->{run}->('registry.test/library/a:latest', 'registry.test/library/b:latest', 'registry.test/library/c:latest');
	is $summary->{pushed}, 0, 'fatal: nothing else was pushed';
	is scalar(@{ $summary->{failures} }), 1, 'fatal: one failure (the others were never started)';
	is $summary->{abort}, 'fatal error', 'fatal: aborted';
	is $t->{put}->exit_code($summary), 2, 'fatal: exit code 2';
	ok !(grep { m{/library/[bc]:} } @{ $ua->log }), 'fatal: the other images were never touched';
	like $t->{err}[0], qr/^ERROR: registry\.test\/library\/a:latest: registry authentication error/, 'fatal: the error';
	like $t->{err}[1], qr/^ERROR: giving up on starting anything new \(fatal error\)/, 'fatal: says it is giving up';
	is_deeply [ $t->{put}->summary_lines($summary) ], [ 'Summary: 0 pushed, 0 skipped, 1 failed', '  failed: registry.test/library/a:latest', '  aborted early: fatal error' ], 'fatal: summary';
}

# whatever was already in flight when we gave up is allowed to finish
{
	my $ua = FakeUA->new;
	my $library = { %{ simple_library($ua, 'a') }, %{ simple_library($ua, 'b') }, %{ simple_library($ua, 'c') } };
	$ua->fail(sub ($op, $ref, $detail) {
		return Bashbrew::Error->fatal('registry authentication error: 401 -- unauthorized') if $op eq 'PUT' and $ref =~ m{/library/a:};
		return;
	});
	my $t = setup($library, ua => $ua, concurrency => 2);
	my $summary = $t->{run}->('registry.test/library/a:latest', 'registry.test/library/b:latest', 'registry.test/library/c:latest');
	is $summary->{pushed}, 1, 'in flight: the one that was already started finished';
	ok $ua->repos->{'registry.test/library/b'}{tags}{latest}, 'in flight: and really did get pushed';
	ok !$ua->repos->{'registry.test/library/c'}, 'in flight: but the one that had not started never did';
	is $t->{put}->exit_code($summary), 2, 'in flight: exit code 2';
}

# too many failures in a row means something is systemically wrong
{
	my $ua = FakeUA->new;
	my $library = { map { %{ simple_library($ua, "img$_") } } 1 .. 6 };
	$ua->fail(sub ($op, $ref, $detail) { return $op eq 'get_manifest' ? Bashbrew::Error->tag('registry is on fire') : undef });
	my $t = setup($library, ua => $ua, maxConsecutiveFailures => 3);
	my $summary = $t->{run}->(map { "registry.test/library/img$_:latest" } 1 .. 6);
	is scalar(@{ $summary->{failures} }), 3, 'streak: gave up after three failures';
	is $summary->{abort}, '3 failures in a row', 'streak: right reason';
	is $t->{put}->exit_code($summary), 2, 'streak: exit code 2';
	ok !(grep { m{/img[456]:} } @{ $ua->log }), 'streak: the rest were never started';
}
# ... but a success in between starts the count over
{
	my $ua = FakeUA->new;
	my @names = qw( bad1 bad2 ok1 bad3 bad4 ok2 );
	my $library = { map { %{ simple_library($ua, $_) } } @names };
	$ua->fail(sub ($op, $ref, $detail) { return $op eq 'get_manifest' && $ref =~ m{/bad\d:} ? Bashbrew::Error->tag('just this one is on fire') : undef });
	my $t = setup($library, ua => $ua, maxConsecutiveFailures => 3);
	my $summary = $t->{run}->(map { "registry.test/library/$_:latest" } @names);
	is scalar(@{ $summary->{failures} }), 4, 'streak reset: all four failures recorded';
	is $summary->{pushed}, 2, 'streak reset: both good ones pushed';
	ok !$summary->{abort}, 'streak reset: not aborted';
	is $t->{put}->exit_code($summary), 1, 'streak reset: exit code 1';
}

# what the registry says about a push is checked
{
	my $ua = FakeUA->new(putDigest => 'sha256:' . ('0' x 64));
	my $t = setup(simple_library($ua, 'foo'), ua => $ua);
	my $summary = $t->{run}->('registry.test/library/foo:latest');
	is scalar(@{ $summary->{failures} }), 1, 'wrong digest: failed';
	like $t->{err}[0], qr/expected 'sha256:[0-9a-f]{64}', got 'sha256:0{64}' \(for 'registry\.test\/library\/foo:latest'\)/, 'wrong digest: says what was expected';
}
{
	my $ua = FakeUA->new(putDigest => 0);
	my $t = setup(simple_library($ua, 'foo'), ua => $ua);
	my $summary = $t->{run}->('registry.test/library/foo:latest');
	is $summary->{pushed}, 1, 'no digest header: still counts as pushed';
	like $t->{out}[0], qr/^Pushed registry\.test\/library\/foo:latest \(unknown digest\)$/, 'no digest header: output';
	like $t->{err}[0], qr/^WARNING: missing 'Docker-Content-Digest: sha256:[0-9a-f]{64}' header \(for 'registry\.test\/library\/foo:latest'\)$/, 'no digest header: warning';
}

# the registry refusing things in the wrong order would be a failure (so make sure the fake really does that)
{
	my $ua = FakeUA->new;
	my $library = simple_library($ua, 'foo');
	# nothing is ever mounted, so the image pushes cannot work
	$ua->fail(sub ($op, $ref, $detail) { return $op eq 'POST' ? Bashbrew::Error->tag('mounts are broken') : undef });
	my $t = setup($library, ua => $ua);
	my $summary = $t->{run}->('registry.test/library/foo:latest');
	is scalar(@{ $summary->{failures} }), 1, 'ordering: failed when mounting failed';
	like $t->{err}[0], qr/mounts are broken/, 'ordering: the mount error is what is reported';
	ok !(grep { m{^PUT} } @{ $ua->log }), 'ordering: nothing was pushed after the mounts failed';
}

# without any images there is nothing to do (and nothing to crash on)
{
	my $t = setup({});
	my $summary = $t->{run}->();
	is $t->{put}->exit_code($summary), 0, 'no images: exit code 0';
}

done_testing();
