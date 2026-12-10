package Bashbrew::ImageIndex;
use Mojo::Base -strict, -signatures;

# pure (no network, no promises) helpers for turning what registries tell us about per-architecture images into one multi-architecture image index

use Bashbrew qw( arch_to_platform );
use Bashbrew::Digest qw( digest_of digest_parse );
use Bashbrew::Error;
use Bashbrew::RegistryUserAgent;
use Exporter 'import';
use Mojo::JSON;

our @EXPORT_OK = qw(
	arch_descriptors
	build_index
	manifest_blob_digests
	needs_os_version
	sort_manifests
);

# input: bashbrew architecture name ("arm32v7", "windows-amd64", etc), and the result of "get_manifest_p" for the image (or image index) that architecture's repository has for the tag
# output: list of descriptors (hashrefs with mediaType, digest, size, platform, and maybe annotations) suitable for including in our image index
# - only images for exactly the platform we expect (so an "riscv64" repository can't poison us with anything other than "riscv64" images)
# - plus any "Docker-style" attestation manifests that refer to those images
# - platforms are normalized (every platform has at least "os" and "architecture", and "variant" matches what we expect)
sub arch_descriptors ($arch, $manifestData) {
	my ($mediaType, $digest, $size, $manifest) = @$manifestData{qw( mediaType digest size manifest )};
	my %platform = arch_to_platform($arch);

	my @manifests;
	if (Bashbrew::RegistryUserAgent::is_media_image_list($mediaType)) {
		die Bashbrew::Error->tag("index is missing 'manifests'") unless 'ARRAY' eq ref($manifest->{manifests} // '');
		push @manifests, @{ $manifest->{manifests} };
	}
	elsif (Bashbrew::RegistryUserAgent::is_media_image_manifest($mediaType)) {
		push @manifests, {
			mediaType => $mediaType,
			size => $size,
			digest => $digest,
		};
	}
	else {
		die Bashbrew::Error->tag("unknown mediaType '$mediaType'");
	}

	# filter out objects we know we don't want (not a hashref, missing required fields, nonsensical "platform" or "annotations")
	@manifests = grep {
		# https://specs.opencontainers.org/image-spec/descriptor/?v=v1.0.1
		'HASH' eq ref($_)
		&& $_->{mediaType} && $_->{digest} && $_->{size}
		&& (!defined $_->{platform} || 'HASH' eq ref($_->{platform}))
		&& (!defined $_->{annotations} || 'HASH' eq ref($_->{annotations}))
	} @manifests;

	# filter objects down to just fields we care about (and copy the parts we modify below, so we never change the cached manifest we got them from)
	# normalize the result a bit (delete empty annotations and make sure platform is an object and that every platform has at least "os" and "architecture")
	@manifests = map {
		# https://specs.opencontainers.org/image-spec/descriptor/?v=v1.0.1
		+{
			%{ $_ }{qw( mediaType digest size )},
			(defined $_->{annotations} ? (annotations => { %{ $_->{annotations} } }) : ()),
			platform => { %{ $_->{platform} // {} } },
		}
	} @manifests;
	for my $item (@manifests) {
		for my $key (qw( os architecture )) {
			$item->{platform}{$key} //= $platform{$key};
		}
	}

	# now that we have a list of potential manifests, let's filter it based on %platform's "os" and "architecture" (avoids "riscv64" from being able to poison us with anything other than riscv64-tagged manifests)
	my @filteredManifests = grep {
		Bashbrew::RegistryUserAgent::is_media_image_manifest($_->{mediaType})
		&& $_->{platform}{os} eq $platform{os}
		&& $_->{platform}{architecture} eq $platform{architecture}
	} @manifests;
	# normalize "platform" objects (esp. for "variant")
	for my $item (@filteredManifests) {
		for my $key (keys %platform) {
			$item->{platform}{$key} = $platform{$key};
		}
	}

	# include any relevant "Docker-style" attachments (https://github.com/moby/buildkit/pull/2983, https://github.com/moby/buildkit/pull/3129, etc)
	my %digests = map { $_ => 1 } map { $_->{digest} } @filteredManifests;
	push @filteredManifests, grep {
		$_->{mediaType} eq Bashbrew::RegistryUserAgent::MEDIA_OCI_MANIFEST_V1
		&& $_->{platform}{os} eq 'unknown'
		&& $_->{platform}{architecture} eq 'unknown'
		&& $_->{annotations}
		&& $digests{$_->{annotations}{'vnd.docker.reference.digest'} // ''}
		&& $_->{annotations}{'vnd.docker.reference.type'}
	} @manifests;

	# these digests end up in URLs we request and in the index we push, so they'd better be real digests
	for my $item (@filteredManifests) {
		eval { digest_parse($item->{digest}); 1 } or die Bashbrew::Error->tag("invalid descriptor for '$arch': $@");
	}

	return @filteredManifests;
}

# input: a descriptor from "arch_descriptors"
# output: whether we need to go fetch the image config to find the "os.version" for its platform (Windows images are only usable if the index says which version they're for)
sub needs_os_version ($item) {
	return
		Bashbrew::RegistryUserAgent::is_media_image_manifest($item->{mediaType})
		&& $item->{platform}{os} eq 'windows'
		&& !$item->{platform}{'os.version'}
	;
}

# input: decoded JSON of an image manifest
# output: list of digests of the blobs that would need to exist in a repository for it to be able to push that manifest (the config, and any layers that don't just have a URL to download from)
sub manifest_blob_digests ($manifest) {
	my @digests = (
		$manifest->{config}{digest},
		map { $_->{urls} ? () : $_->{digest} } @{ $manifest->{layers} // [] }
	);
	for my $digest (@digests) {
		eval { digest_parse($digest); 1 } or die Bashbrew::Error->tag("invalid blob digest in manifest: $@");
	}
	return @digests;
}

# input: version strings like "10.0.20348.2227"
# output: -1, 0, or 1 (like "<=>", but "natural": runs of digits compare as numbers, so "10.0.9" is less than "10.0.10")
sub _version_cmp ($left, $right) {
	my @left = $left =~ m{ [0-9]+ | [^0-9]+ }xg;
	my @right = $right =~ m{ [0-9]+ | [^0-9]+ }xg;
	while (@left && @right) {
		my ($l, $r) = (shift @left, shift @right);
		my $cmp = ($l =~ m{ ^ [0-9] }x && $r =~ m{ ^ [0-9] }x)
			? $l <=> $r # both numeric
			: $l cmp $r;
		return $cmp if $cmp;
	}
	return @left <=> @right; # whichever one has more left over is the greater
}

# input: list of descriptors (from "arch_descriptors", for however many architectures)
# output: the same list, but with images for the same "os" and "architecture" that have an "os.version" (ie, Windows) in reverse version order (newest first) -- everything else stays exactly where it was (even relative to those)
# TODO the Go/jq tooling in docker-library/meta-scripts has a much more complete (and strict) ordering for image indexes, which we should match someday (but it would change every index digest, so it would mean repushing everything once)
# - total order: os ("linux" first), architecture ("amd64" and "arm64" first), variant (descending), "os.version" (descending)
# - attestation manifests right next to their subject (instead of after all the images for an architecture)
# - the (alphabetical) sort of bashbrew architecture names in "bin/put-multiarch.pl" is what decides architecture order today ("arm32v5" before "arm64v8", etc)
# https://github.com/docker-library/meta-scripts/blob/1b79091a2808c8460563dc1880be43ec4859e932/oci.jq#L44-L53 (sort_split_platform)
# https://github.com/docker-library/meta-scripts/blob/1b79091a2808c8460563dc1880be43ec4859e932/oci.jq#L84-L98 (sort_attestations and sort_manifests)
sub sort_manifests (@manifests) {
	# which positions hold sortable images, grouped by "os" and "architecture" (and only ever sorted relative to the others in the same group)
	my %groups;
	for my $i (0 .. $#manifests) {
		my $platform = $manifests[$i]{platform};
		next unless $platform;
		next if grep { !$platform->{$_} } qw( os architecture os.version );
		push @{ $groups{ $platform->{os} . "\0" . $platform->{architecture} } }, $i;
	}

	my @sorted = @manifests;
	for my $positions (values %groups) {
		# newest first (and ties stay in their original order)
		my @items = sort {
			_version_cmp($manifests[$b]{platform}{'os.version'}, $manifests[$a]{platform}{'os.version'})
			|| $a <=> $b
		} @$positions;
		@sorted[@$positions] = @manifests[@items];
	}
	return @sorted;
}

# input: list of (already sorted) descriptors
# output: hashref with the "index" itself, its "mediaType", the exact "json" (as bytes) we would push for it, and the "digest" of that JSON
# (if our first image uses a Docker media type, we use a Docker manifest list for our outer wrapper, otherwise we default to the OCI image index)
sub build_index (@manifests) {
	my $mediaType = (@manifests && $manifests[0]{mediaType} eq Bashbrew::RegistryUserAgent::MEDIA_MANIFEST_V2)
		? Bashbrew::RegistryUserAgent::MEDIA_MANIFEST_LIST
		: Bashbrew::RegistryUserAgent::MEDIA_OCI_INDEX_V1;
	my $index = {
		schemaVersion => 2,
		mediaType => $mediaType,
		manifests => \@manifests,
	};
	my $json = Mojo::JSON::encode_json($index);
	return {
		index => $index,
		mediaType => $mediaType,
		json => $json,
		digest => digest_of('sha256', $json),
	};
}

1;
