package Bashbrew::PutMultiarch;
use Mojo::Base -base, -signatures;

# the guts of "bin/put-multiarch.pl" (everything except command line handling), with the registry client and "bashbrew" injected so it can be tested without either

use Bashbrew ();
use Bashbrew::Error;
use Bashbrew::ImageIndex qw(
	arch_descriptors
	build_index
	manifest_blob_digests
	needs_os_version
	sort_manifests
);
use Bashbrew::RegistryUserAgent;
use Bashbrew::RemoteImageRef;
use List::Util;
use Mojo::Promise;

# something that quacks like Bashbrew::RegistryUserAgent
has 'ua';

# a sub that takes "bashbrew" arguments and returns what it printed (see "bashbrew" in Bashbrew.pm)
has runBashbrew => sub { \&Bashbrew::bashbrew };

# whether to just say what we would do (and do none of the pushing)
has dryRun => 0;

# how many images we work on at once
has concurrency => 8;

# how many failures in a row (without a single success in between) before we decide something is systemically wrong and stop starting new work
has maxConsecutiveFailures => 10;

# where output (what we pushed, skipped, or would push) and errors go
has out => sub { sub ($line) { say $line } };
has err => sub { sub ($line) { say {*STDERR} $line } };

# like "Mojo::Promise->map", but an empty list of items is fine (instead of dying)
sub _map_p ($concurrency, $cb, @items) {
	return Mojo::Promise->resolve unless @items;
	return Mojo::Promise->map({ concurrency => $concurrency }, $cb, @items);
}

# input: a list of images ("namespace/name" for all of their tags, or "namespace/name:tag" for just one)
# output: a promise that is always resolved (never rejected) with a summary hashref (see "exit_code" and "summary_lines")
# - problems with one tag (bad data, failed push, etc) are recorded and we carry on with the rest
# - problems that make carrying on pointless (see Bashbrew::Error) or too many failures in a row stop us from starting anything new (but whatever is already in flight is allowed to finish)
sub run_p ($self, @images) {
	my $summary = $self->{summary} = {
		pushed => 0,
		skipped => 0,
		wouldPush => 0,
		failures => [], # { what => 'foo/bar:baz', error => Bashbrew::Error }
		abort => undef, # why we stopped starting new work (if we did)
		streak => 0, # failures in a row
	};
	return _map_p($self->concurrency, sub ($img) { $self->_image_p($img) }, @images)->then(sub { $summary });
}

# input: summary from "run_p"
# output: the exit code for the process (0 if everything worked, 1 if some tags failed, 2 if we gave up early)
sub exit_code ($self, $summary) {
	return 2 if $summary->{abort};
	return 1 if @{ $summary->{failures} };
	return 0;
}

# input: summary from "run_p"
# output: list of lines describing what happened
sub summary_lines ($self, $summary) {
	my @counts = (
		"$summary->{pushed} pushed",
		"$summary->{skipped} skipped",
		($self->dryRun ? "$summary->{wouldPush} would push" : ()),
		scalar(@{ $summary->{failures} }) . ' failed',
	);
	return (
		'Summary: ' . join(', ', @counts),
		(map { "  failed: $_->{what}" } @{ $summary->{failures} }),
		($summary->{abort} ? "  aborted early: $summary->{abort}" : ()),
	);
}

# an error occurred (and we are done with it after this, so this never throws)
sub _failure ($self, $what, $err) {
	my $summary = $self->{summary};
	my $error = Bashbrew::Error->wrap($err, $what);
	push @{ $summary->{failures} }, { what => $what, error => $error };
	my $message = "$error";
	chomp $message;
	$self->err->("ERROR: $message");
	if ($error->is_fatal) {
		$self->_abort('fatal error');
	}
	elsif (++$summary->{streak} >= $self->maxConsecutiveFailures) {
		$self->_abort("$summary->{streak} failures in a row");
	}
	return;
}

sub _abort ($self, $why) {
	my $summary = $self->{summary};
	return if $summary->{abort};
	$summary->{abort} = $why;
	$self->err->("ERROR: giving up on starting anything new ($why); letting what is already in flight finish");
	return;
}

# something worked (and "nothing to do" does not count, since it did not involve any registries)
sub _success ($self, $status) {
	my $summary = $self->{summary};
	if ($status eq 'pushed') {
		$summary->{pushed}++;
	}
	elsif ($status eq 'skipped') {
		$summary->{skipped}++;
	}
	elsif ($status eq 'would-push') {
		$summary->{wouldPush}++;
	}
	else {
		return;
	}
	$summary->{streak} = 0;
	return;
}

sub _image_p ($self, $img) {
	return Mojo::Promise->resolve if $self->{summary}{abort};

	# (starting from a resolved promise turns anything that dies in here into a rejection, which we then record)
	return Mojo::Promise->resolve->then(sub {
		die Bashbrew::Error->tag("image '$img' is missing explicit namespace -- bailing to avoid accidental push to 'library'") unless $img =~ m!/!;

		my $ref = Bashbrew::RemoteImageRef->new($img);

		my @refs = $ref->tag
			? ( $ref )
			: (
				map { $ref->clone->tag((split /:/)[1]) }
				List::Util::uniq sort
				split /\n/, $self->runBashbrew->('list', $ref->repo_name)
			);
		return unless @refs; # no tags, nothing to do! (opensuse, etc)

		return _map_p(1, sub ($ref) { $self->_ref_p($ref) }, @refs);
	})->catch(sub ($err) { $self->_failure($img, $err) });
}

sub _ref_p ($self, $ref) {
	return Mojo::Promise->resolve if $self->{summary}{abort};

	return Mojo::Promise->resolve->then(sub { $self->_put_ref_p($ref) })->then(
		sub ($status) { $self->_success($status) },
		sub ($err) { $self->_failure("$ref", $err) },
	);
}

# get list of manifest list items for a particular architecture
sub _arch_p ($self, $arch, $archRef) {
	my $ua = $self->ua;
	return $ua->get_manifest_p($archRef)->then(sub ($manifestData = undef) {
		return unless $manifestData;

		my @filteredManifests = eval { arch_descriptors($arch, $manifestData) };
		die Bashbrew::Error->wrap($@, "'$archRef'") if $@;
		return unless @filteredManifests; # nothing usable for this architecture (same as if it did not exist)

		# if we're looking at Windows, we need to make an effort to fetch the "os.version" value from the config for the platform object
		return _map_p(3, sub ($item) {
			return Mojo::Promise->resolve($item) unless needs_os_version($item);
			return $ua->get_manifest_p($archRef->clone->digest($item->{digest}))->then(sub ($manifestData = undef) {
				return $item unless $manifestData;
				my $manifest = $manifestData->{manifest};
				return $item unless $manifest->{config} and $manifest->{config}{digest};
				return $ua->get_blob_p($archRef->clone->digest($manifest->{config}{digest}))->then(sub ($config = undef) {
					if ($config && $config->{'os.version'}) {
						$item->{platform}{'os.version'} = $config->{'os.version'};
					}
					return $item;
				});
			});
		}, @filteredManifests)->then(sub (@manifests) {
			@manifests = map { @$_ } @manifests;
			return ($archRef, \@manifests);
		});
	});
}

# resolves to a list of tuples ([ 'manifest', $ref ] or [ 'blob', $ref ]) of everything that is not yet in the target repository that needs to be for $sourceRef to be pushed there
sub _needed_artifacts_p ($self, $targetRef, $sourceRef) {
	my $ua = $self->ua;
	return $ua->head_manifest_p($targetRef->clone->digest($sourceRef->digest))->then(sub ($exists) {
		return if $exists;

		return $ua->get_manifest_p($sourceRef)->then(sub ($manifestData = undef) {
			return unless $manifestData;

			my $manifest = $manifestData->{manifest};
			die "this should never happen: $manifestData->{mediaType}" unless Bashbrew::RegistryUserAgent::is_media_image_manifest($manifestData->{mediaType}); # sanity check
			my @blobs = eval { manifest_blob_digests($manifest) };
			die Bashbrew::Error->wrap($@, "'$sourceRef'") if $@;

			return Mojo::Promise->all(
				Mojo::Promise->resolve([ 'manifest', $sourceRef ]),
				_map_p(3, sub ($blob) {
					return $ua->head_blob_p($targetRef->clone->digest($blob))->then(sub ($exists) {
						return if $exists;
						return 'blob', $sourceRef->clone->digest($blob);
					});
				}, @blobs),
			)->then(sub { map { @$_ } @_ });
		});
	});
}

# push everything in @neededArtifactTasks (subs that return promises for lists of tuples from "_needed_artifacts_p") into the repository for $ref
sub _push_artifacts_p ($self, $ref, @neededArtifactTasks) {
	my $ua = $self->ua;
	return _map_p(1, sub ($task) { $task->() }, @neededArtifactTasks)->then(sub (@neededArtifacts) {
		@neededArtifacts = map { @$_ } @neededArtifacts;
		# now "@neededArtifacts" is a list of tuples of the format [ type, ref ], ready for cross-repo mounting / PUTing (where type is "blob" or "manifest")
		my @mountBlobTasks;
		my @putManifestTasks;
		for my $neededArtifact (@neededArtifacts) {
			next unless @$neededArtifact;
			my ($type, $artifactRef) = @$neededArtifact;
			if ($type eq 'blob') {
				# https://specs.opencontainers.org/distribution-spec/?v=v1.0.0#mounting-a-blob-from-another-repository
				push @mountBlobTasks, sub { $ua->authenticated_registry_req_p(
					POST => $ref,
					'repository:' . $ref->repo . ':push repository:' . $artifactRef->repo . ':pull',
					'blobs/uploads/?mount=' . $artifactRef->digest . '&from=' . $artifactRef->repo,
				) };
			}
			elsif ($type eq 'manifest') {
				push @putManifestTasks, sub { $ua->get_manifest_p($artifactRef)->then(sub ($manifestData = undef) {
					return unless $manifestData;
					return $ua->authenticated_registry_req_p(
						PUT => $ref,
						'repository:' . $ref->repo . ':push',
						'manifests/' . $artifactRef->digest,
						$manifestData->{mediaType}, $manifestData->{verbatim},
					)->then(sub ($tx) {
						if (my $err = $tx->error) {
							die "Failed to PUT $artifactRef to $ref: " . $err->{message};
						}
						return;
					});
				}) };
			}
			else {
				die "this should never happen: $type"; # sanity check
			}
		}

		# mount any necessary blobs
		return _map_p(1, sub ($task) { $task->() }, @mountBlobTasks)->then(sub {
			# ... *then* push any missing image manifests (because they'll fail to push if the blobs aren't pushed first)
			return _map_p(1, sub ($task) { $task->() }, @putManifestTasks);
		});
	});
}

# resolves to what happened: "nothing" (nothing to do), "skipped" (already up to date), "would-push" (dry run), or "pushed"
sub _put_ref_p ($self, $ref) {
	my $ua = $self->ua;

	my @arches = List::Util::uniq sort
		split /\n/, $self->runBashbrew->('cat', '--format', '{{ range .Entries }}{{ range .Architectures }}{{ . }}={{ archNamespace . }}{{ "\n" }}{{ end }}{{ end }}', $ref->repo_name . ':' . $ref->tag);
	return Mojo::Promise->resolve('nothing') unless @arches; # no arches, nothing to do!

	return _map_p(1, sub ($archData) {
		my ($arch, $archNamespace) = split /=/, $archData;
		return Mojo::Promise->reject(Bashbrew::Error->tag("missing arch namespace for '$arch'")) unless $archNamespace;
		my $archRef = Bashbrew::RemoteImageRef->new($archNamespace . '/' . $ref->repo_name . ':' . $ref->tag);
		return Mojo::Promise->reject(Bashbrew::Error->tag("'$archRef' registry does not match '$ref' registry")) unless $archRef->registry_host eq $ref->registry_host;
		return $self->_arch_p($arch, $archRef);
	}, @arches)->then(sub (@archResponses) {
		my @manifestListItems;
		my @neededArtifactTasks;
		for my $archResponse (@archResponses) {
			next unless @$archResponse;
			my ($archRef, $manifestListItems) = @$archResponse;
			push @manifestListItems, @$manifestListItems;
			push @neededArtifactTasks, map { my $digest = $_->{digest}; sub { $self->_needed_artifacts_p($ref, $archRef->clone->digest($digest)) } } @$manifestListItems;
		}

		# sort Windows image manifests to ensure proper order in the image index
		@manifestListItems = sort_manifests(@manifestListItems);

		my $manifestList = build_index(@manifestListItems);
		my $manifestListJson = $manifestList->{json};
		my $manifestListDigest = $manifestList->{digest};

		return $ua->head_manifest_p($ref->clone->digest($manifestListDigest))->then(sub ($exists) {
			# if we already have the manifest we're planning to push in the namespace where we plan to push it, we can skip all blob mounts! \m/
			return if $exists;
			# (we can also skip if we're in "dry run" mode since we only care about the final manifest matching in that case)
			return if $self->dryRun;

			return $self->_push_artifacts_p($ref, @neededArtifactTasks);
		})->then(sub {
			# let's do one final check of the tag we're pushing to see if it's already the manifest we expect it to be (to avoid making literally every image constantly "Updated a few seconds ago" all the time)
			return $ua->head_manifest_p($ref)->then(sub ($digest = undef) {
				if ($digest && $digest eq $manifestListDigest) {
					$self->out->("Skipping $ref ($manifestListDigest)") unless $self->dryRun; # if we're in "dry run" mode, we need clean output
					return 'skipped';
				}

				if ($self->dryRun) {
					$self->out->("Would push $ref ($manifestListDigest)");
					return 'would-push';
				}

				# finally, all necessary blobs and manifests are pushed, we've verified that we do in fact need to push this manifest, so we should be golden to push it!
				return $ua->authenticated_registry_req_p(
					PUT => $ref,
					$ref->repo . ':push',
					'manifests/' . $ref->tag,
					$manifestList->{mediaType}, $manifestListJson
				)->then(sub ($tx) {
					if (my $err = $tx->error) {
						die 'Failed to push manifest list: ' . $err->{message};
					}
					my $digest = $tx->res->headers->header('Docker-Content-Digest');
					$self->out->("Pushed $ref (" . ($digest // 'unknown digest') . ')');
					if (!$digest) {
						$self->err->("WARNING: missing 'Docker-Content-Digest: $manifestListDigest' header (for '$ref')");
					}
					elsif ($manifestListDigest ne $digest) {
						die "expected '$manifestListDigest', got '$digest' (for '$ref')";
					}
					return 'pushed';
				});
			});
		});
	});
}

1;
