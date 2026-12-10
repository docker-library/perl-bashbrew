use Mojo::Base -strict, -signatures;

use File::Temp ();
use Mojo::IOLoop;
use Mojo::IOLoop::Server;
use Mojo::JSON qw( encode_json );
use Mojo::Util qw( b64_encode gzip );
use Mojolicious;
use Test::More;
use bytes ();

use Bashbrew::Digest qw( digest_of );
use Bashbrew::Error;
use Bashbrew::RegistryUserAgent;
use Bashbrew::RemoteImageRef;

# these tests talk to a fake registry on a random localhost port (via the "Mojo::UserAgent" built-in server), so they exercise the real HTTP client behavior (retries, token authentication, compression, etc)

use constant {
	MEDIA_V2 => Bashbrew::RegistryUserAgent::MEDIA_MANIFEST_V2,
	MEDIA_DOCKER_CONFIG => Bashbrew::RegistryUserAgent::MEDIA_DOCKER_CONFIG,
};

my (@notices, %hits, $handler, @requests);
my $app = Mojolicious->new;
$app->log->level('fatal');
$app->hook(before_dispatch => sub ($c) {
	my $key = $c->req->method . ' ' . $c->req->url->path->to_string;
	$hits{$key}++;
	push @requests, { key => $key, headers => $c->req->headers, query => $c->req->url->query };
});
$app->routes->any('/*everything' => sub ($c) { $handler->($c) });

my $registry = Bashbrew::RegistryUserAgent->new(
	insecure => 1,
	defaultRetries => 4, # (so the exponential backoff in the tests below stays short)
	notice => sub ($msg) { push @notices, $msg },
);
$registry->ua->server->app($app);
my $hostPort = $registry->ua->server->nb_url->host_port;
my $deadPort = Mojo::IOLoop::Server->generate_port;

sub ref_for ($path) { return Bashbrew::RemoteImageRef->new("$hostPort/$path") }

# input: a promise
# output: { ok => [ resolved values ] } or { err => rejection reason }
sub settle ($promise) {
	my %result;
	$promise->then(sub { $result{ok} = [ @_ ] }, sub { $result{err} = shift })->wait;
	return \%result;
}

sub respond ($c, $status, $body = '', %headers) {
	$c->res->headers->header($_ => $headers{$_}) for sort keys %headers;
	$c->render(data => $body, status => $status);
}

sub reset_state {
	%hits = ();
	@notices = ();
	@requests = ();
}
sub hits ($method, $path) { return $hits{"$method $path"} // 0 }

# a unique (but valid) schema2 manifest for each test, so the (global, digest-keyed) caches never get in the way
sub manifest ($nonce) {
	return encode_json({
		schemaVersion => 2,
		mediaType => MEDIA_V2,
		config => { mediaType => MEDIA_DOCKER_CONFIG, size => 2, digest => digest_of('sha256', '{}') },
		layers => [],
		annotations => { test => $nonce },
	});
}

# get_manifest_p
{
	reset_state();
	my $body = manifest('get-manifest');
	my $digest = digest_of('sha256', $body);
	$handler = sub ($c) { respond($c, 200, $body, 'Docker-Content-Digest' => $digest, 'Content-Type' => 'application/json') };

	my $r = settle($registry->get_manifest_p(ref_for('gm/basic:tag')));
	is $r->{err}, undef, 'get_manifest_p: no error';
	my $data = $r->{ok}[0];
	is $data->{digest}, $digest, 'get_manifest_p: right digest';
	is $data->{mediaType}, MEDIA_V2, 'get_manifest_p: right mediaType (despite a generic Content-Type)';
	is $data->{size}, length($body), 'get_manifest_p: right size';
	is $data->{verbatim}, $body, 'get_manifest_p: right verbatim bytes';
	is $data->{manifest}{annotations}{test}, 'get-manifest', 'get_manifest_p: decoded manifest';
	is hits(GET => '/v2/gm/basic/manifests/tag'), 1, 'get_manifest_p: one request';

	$r = settle($registry->get_manifest_p(ref_for("gm/basic\@$digest")));
	is_deeply $r->{ok}, [ $data ], 'get_manifest_p: cached by digest';
	is hits(GET => "/v2/gm/basic/manifests/$digest"), 0, 'get_manifest_p: cache hit makes no request';
}

# size is the size of the (decoded) bytes, not the "Content-Length"
{
	reset_state();
	my $body = encode_json({
		schemaVersion => 2,
		mediaType => MEDIA_V2,
		config => { mediaType => MEDIA_DOCKER_CONFIG, size => 2, digest => digest_of('sha256', '{}') },
		layers => [],
		annotations => { test => 'size', unicode => "caf\x{e9} \x{1f433}", padding => 'x' x 2048 },
	});
	ok bytes::length($body) > 2048, 'size test: body is big enough to be worth compressing';
	isnt length("caf\x{e9} \x{1f433}"), bytes::length(Mojo::Util::encode('UTF-8', "caf\x{e9} \x{1f433}")), 'size test: bytes and characters differ for the multi-byte content';
	my $digest = digest_of('sha256', $body);
	my $gzipped = gzip($body);
	cmp_ok length($gzipped), '<', bytes::length($body), 'size test: compressed is smaller than the original';
	$handler = sub ($c) { respond($c, 200, $gzipped, 'Docker-Content-Digest' => $digest, 'Content-Encoding' => 'gzip') };

	my $r = settle($registry->get_manifest_p(ref_for('gm/gzip:tag')));
	is $r->{err}, undef, 'gzipped manifest: no error';
	is $r->{ok}[0]{size}, bytes::length($body), 'gzipped manifest: size is the size of the decoded bytes (not Content-Length)';
	is $r->{ok}[0]{digest}, $digest, 'gzipped manifest: digest verified against the decoded bytes';
	is $r->{ok}[0]{verbatim}, $body, 'gzipped manifest: verbatim is the decoded bytes';
}

# no "Docker-Content-Digest" header means we calculate it
{
	reset_state();
	my $body = manifest('no-digest-header');
	$handler = sub ($c) { respond($c, 200, $body, 'Content-Type' => MEDIA_V2) };

	my $r = settle($registry->get_manifest_p(ref_for('gm/nodigest:tag')));
	is $r->{err}, undef, 'missing Docker-Content-Digest: no error';
	is $r->{ok}[0]{digest}, digest_of('sha256', $body), 'missing Docker-Content-Digest: calculated sha256';
}

# a digest mismatch is retried a few times, then it is an error (and nothing bad gets cached)
{
	reset_state();
	my $good = manifest('mismatch');
	my $digest = digest_of('sha256', $good);
	my $bad = $good . ' '; # still valid JSON, just not what was promised
	$handler = sub ($c) { respond($c, 200, $bad, 'Docker-Content-Digest' => $digest) };

	my $r = settle($registry->get_manifest_p(ref_for('gm/mismatch:tag')));
	isa_ok $r->{err}, 'Bashbrew::Error', 'mismatch: error';
	is $r->{err}->level, 'tag', 'mismatch: tag-level';
	like "$r->{err}", qr/^digest mismatch fetching '\Q$hostPort\E\/gm\/mismatch:tag': expected '\Q$digest\E', got '\Qsha256:\E[0-9a-f]{64}'/, 'mismatch: right message';
	is hits(GET => '/v2/gm/mismatch/manifests/tag'), 3, 'mismatch: tried three times';

	$handler = sub ($c) { respond($c, 200, $good, 'Docker-Content-Digest' => $digest) };
	$r = settle($registry->get_manifest_p(ref_for('gm/mismatch:tag')));
	is $r->{err}, undef, 'mismatch: fine once the registry behaves (nothing bad was cached)';
	is $r->{ok}[0]{verbatim}, $good, 'mismatch: right content';
}

# a transient bad transfer is fine
{
	reset_state();
	my $good = manifest('transient');
	my $digest = digest_of('sha256', $good);
	$handler = sub ($c) {
		respond($c, 200, hits(GET => '/v2/gm/transient/manifests/tag') == 1 ? substr($good, 0, 20) : $good, 'Docker-Content-Digest' => $digest);
	};

	my $r = settle($registry->get_manifest_p(ref_for('gm/transient:tag')));
	is $r->{err}, undef, 'transient mismatch: no error';
	is $r->{ok}[0]{verbatim}, $good, 'transient mismatch: right content';
	is hits(GET => '/v2/gm/transient/manifests/tag'), 2, 'transient mismatch: tried twice';
}

# when we ask for a digest, that's what we verify against (no matter what the registry claims)
{
	reset_state();
	my $good = manifest('by-digest');
	my $digest = digest_of('sha256', $good);
	my $other = manifest('by-digest-other');
	$handler = sub ($c) { respond($c, 200, $other, 'Docker-Content-Digest' => digest_of('sha256', $other)) };

	my $r = settle($registry->get_manifest_p(ref_for("gm/bydigest\@$digest")));
	isa_ok $r->{err}, 'Bashbrew::Error', 'by digest: error';
	like "$r->{err}", qr/digest mismatch fetching .*expected '\Q$digest\E'/, 'by digest: verified against the digest we asked for';
}

# sha512 works too
{
	reset_state();
	my $body = manifest('sha512');
	my $digest = digest_of('sha512', $body);
	$handler = sub ($c) { respond($c, 200, $body, 'Docker-Content-Digest' => $digest) };

	my $r = settle($registry->get_manifest_p(ref_for('gm/sha512:tag')));
	is $r->{err}, undef, 'sha512: no error';
	is $r->{ok}[0]{digest}, $digest, 'sha512: right digest';
}

# a digest from the registry that we do not understand is an error
{
	reset_state();
	my $body = manifest('weird-digest');
	$handler = sub ($c) { respond($c, 200, $body, 'Docker-Content-Digest' => 'sha384:' . ('f' x 96)) };

	my $r = settle($registry->get_manifest_p(ref_for('gm/weird:tag')));
	isa_ok $r->{err}, 'Bashbrew::Error', 'unsupported digest: error';
	like "$r->{err}", qr/unsupported digest algorithm/, 'unsupported digest: right message';
}

# not-found and unauthorized both mean "no such manifest" (and neither is retried)
for my $status (404, 401) {
	reset_state();
	$handler = sub ($c) { respond($c, $status, '{"errors":[]}') };

	my $r = settle($registry->get_manifest_p(ref_for("gm/status$status:tag")));
	is $r->{err}, undef, "$status: no error";
	is scalar(@{ $r->{ok} }), 0, "$status: resolves to nothing";
	is hits(GET => "/v2/gm/status$status/manifests/tag"), 1, "$status: not retried";
}

# unsupported manifests (schema1, etc) are errors
{
	reset_state();
	my $body = encode_json({ schemaVersion => 1, name => 'foo', fsLayers => [] });
	$handler = sub ($c) { respond($c, 200, $body, 'Docker-Content-Digest' => digest_of('sha256', $body)) };

	my $r = settle($registry->get_manifest_p(ref_for('gm/schema1:tag')));
	isa_ok $r->{err}, 'Bashbrew::Error', 'schema1: error';
	is $r->{err}->level, 'tag', 'schema1: tag-level';
	like "$r->{err}", qr/unsupported manifest '\Q$hostPort\E\/gm\/schema1:tag': unsupported schemaVersion: 1/, 'schema1: right message';
}
{
	reset_state();
	my $body = 'this is not JSON';
	$handler = sub ($c) { respond($c, 200, $body, 'Docker-Content-Digest' => digest_of('sha256', $body)) };

	my $r = settle($registry->get_manifest_p(ref_for('gm/notjson:tag')));
	isa_ok $r->{err}, 'Bashbrew::Error', 'not JSON: error';
	like "$r->{err}", qr/bad or missing JSON/, 'not JSON: right message';
}

# retries
{
	reset_state();
	my $body = manifest('retry-5xx');
	my $digest = digest_of('sha256', $body);
	$handler = sub ($c) {
		return respond($c, 500, 'oops') if hits(GET => '/v2/rt/flaky/manifests/tag') <= 2;
		respond($c, 200, $body, 'Docker-Content-Digest' => $digest);
	};

	my $r = settle($registry->get_manifest_p(ref_for('rt/flaky:tag')));
	is $r->{err}, undef, '5xx then success: no error';
	is $r->{ok}[0]{digest}, $digest, '5xx then success: right result';
	is hits(GET => '/v2/rt/flaky/manifests/tag'), 3, '5xx then success: three requests';
	is scalar(@notices), 2, '5xx then success: two notices';
	like $notices[0], qr/^retrying a request \(http:\/\/\Q$hostPort\E\/v2\/rt\/flaky\/manifests\/tag -> 500\); 3 tries remain$/, '5xx then success: right notice';
}
{
	reset_state();
	$handler = sub ($c) { respond($c, 503, 'down') };

	my $r = settle($registry->get_manifest_p(ref_for('rt/down:tag')));
	like $r->{err}, qr/unexpected response code fetching '\Q$hostPort\E\/rt\/down:tag': 503/, 'persistent 5xx: gives up with the status';
	is hits(GET => '/v2/rt/down/manifests/tag'), 4, 'persistent 5xx: exactly defaultRetries requests';
}
for my $status (400, 403, 409) {
	reset_state();
	$handler = sub ($c) { respond($c, $status, 'no') };

	my $r = settle($registry->get_manifest_p(ref_for("rt/status$status:tag")));
	like $r->{err}, qr/unexpected response code fetching .*: $status/, "$status: error";
	is hits(GET => "/v2/rt/status$status/manifests/tag"), 1, "$status: not retried";
}
{
	reset_state();
	my $r = settle($registry->get_manifest_p(Bashbrew::RemoteImageRef->new("127.0.0.1:$deadPort/rt/refused:tag")));
	isa_ok $r->{err}, 'Bashbrew::Error', 'connection refused: error';
	like "$r->{err}", qr/^GET http:\/\/127\.0\.0\.1:$deadPort\/v2\/rt\/refused\/manifests\/tag: /, 'connection refused: error says what was being requested';
	is scalar(@notices), 3, 'connection refused: retried (defaultRetries - 1 times)';
	like $notices[0], qr/-> /, 'connection refused: notice includes the reason';
}

# get_blob_p
{
	reset_state();
	my $blob = encode_json({ 'os.version' => '10.0.20348.2227', test => 'blob' });
	my $digest = digest_of('sha256', $blob);
	$handler = sub ($c) { respond($c, 200, $blob) };

	my $r = settle($registry->get_blob_p(ref_for("bl/ok\@$digest")));
	is $r->{err}, undef, 'get_blob_p: no error';
	is_deeply $r->{ok}[0], { 'os.version' => '10.0.20348.2227', test => 'blob' }, 'get_blob_p: decoded JSON';
	$r = settle($registry->get_blob_p(ref_for("bl/ok\@$digest")));
	is hits(GET => "/v2/bl/ok/blobs/$digest"), 1, 'get_blob_p: cached';

	reset_state();
	my $badDigest = digest_of('sha256', 'something else entirely');
	$r = settle($registry->get_blob_p(ref_for("bl/bad\@$badDigest")));
	isa_ok $r->{err}, 'Bashbrew::Error', 'get_blob_p mismatch: error';
	like "$r->{err}", qr/digest mismatch fetching blob/, 'get_blob_p mismatch: right message';
	is hits(GET => "/v2/bl/bad/blobs/$badDigest"), 3, 'get_blob_p mismatch: tried three times';

	reset_state();
	$handler = sub ($c) { respond($c, 404, '') };
	$r = settle($registry->get_blob_p(ref_for('bl/missing@' . digest_of('sha256', 'missing'))));
	is $r->{err}, undef, 'get_blob_p 404: no error';
	is scalar(@{ $r->{ok} }), 0, 'get_blob_p 404: resolves to nothing';

	ok !eval { $registry->get_blob_p(ref_for('bl/nodigest:tag')); 1 }, 'get_blob_p requires a digest';
}

# head_manifest_p (and the cache, which is by repository and digest, regardless of tag)
{
	reset_state();
	my $digest = digest_of('sha256', 'head-manifest');
	$handler = sub ($c) { respond($c, 200, '', 'Docker-Content-Digest' => $digest) };

	my $r = settle($registry->head_manifest_p(ref_for('hm/repo:one')));
	is $r->{ok}[0], $digest, 'head_manifest_p: right digest';
	is hits(HEAD => '/v2/hm/repo/manifests/one'), 1, 'head_manifest_p: one request';
	$r = settle($registry->head_manifest_p(ref_for('hm/repo:two')));
	is hits(HEAD => '/v2/hm/repo/manifests/two'), 1, 'head_manifest_p: a different tag is a different request';
	$r = settle($registry->head_manifest_p(ref_for("hm/repo\@$digest")));
	is $r->{ok}[0], $digest, 'head_manifest_p: cached by digest';
	$r = settle($registry->head_manifest_p(ref_for("hm/repo:three\@$digest")));
	is $r->{ok}[0], $digest, 'head_manifest_p: cached by digest (even with a tag)';
	is_deeply [ sort keys %hits ], [ 'HEAD /v2/hm/repo/manifests/one', 'HEAD /v2/hm/repo/manifests/two' ], 'head_manifest_p: no other requests were made';
	$r = settle($registry->head_manifest_p(ref_for("hm/other\@$digest")));
	is hits(HEAD => "/v2/hm/other/manifests/$digest"), 1, 'head_manifest_p: a different repository is not cached';

	reset_state();
	$handler = sub ($c) { respond($c, 200, '', 'Docker-Content-Digest' => 'sha256:nope') };
	$r = settle($registry->head_manifest_p(ref_for('hm/invalid:tag')));
	isa_ok $r->{err}, 'Bashbrew::Error', 'head_manifest_p invalid digest: error';
	like "$r->{err}", qr/invalid digest from HEADing manifest/, 'head_manifest_p invalid digest: right message';

	$handler = sub ($c) { respond($c, 200, '') };
	$r = settle($registry->head_manifest_p(ref_for('hm/missing:tag')));
	like $r->{err}, qr/missing digest from HEADing manifest/, 'head_manifest_p missing digest: right message';

	$handler = sub ($c) { respond($c, 404, '') };
	$r = settle($registry->head_manifest_p(ref_for('hm/notfound:tag')));
	is_deeply $r->{ok}, [ undef ], 'head_manifest_p 404: undef';
}

# head_blob_p
{
	reset_state();
	my $digest = digest_of('sha256', 'head-blob');
	$handler = sub ($c) { respond($c, 200, '') };

	my $r = settle($registry->head_blob_p(ref_for("hb/repo:one\@$digest")));
	is_deeply $r->{ok}, [ 1 ], 'head_blob_p: exists';
	$r = settle($registry->head_blob_p(ref_for("hb/repo:two\@$digest")));
	is_deeply $r->{ok}, [ 1 ], 'head_blob_p: exists (cached, even with a different tag)';
	is hits(HEAD => "/v2/hb/repo/blobs/$digest"), 1, 'head_blob_p: only one request';

	$handler = sub ($c) { respond($c, 404, '') };
	$r = settle($registry->head_blob_p(ref_for('hb/repo@' . digest_of('sha256', 'head-blob-missing'))));
	is_deeply $r->{ok}, [ 0 ], 'head_blob_p: missing';
}

# authenticated requests
{
	my $dockerConfig = File::Temp->newdir;
	my $writeConfig = sub (%auths) {
		open my $fh, '>', "$dockerConfig/config.json" or die "failed to write config.json: $!";
		print $fh encode_json({ auths => { map { $_ => { auth => b64_encode($auths{$_}, '') } } keys %auths } });
		close $fh or die "failed to close config.json: $!";
	};
	$writeConfig->($hostPort => 'user:pass');
	local $ENV{DOCKER_CONFIG} = "$dockerConfig";

	my $scope = 'repository:au/repo:push repository:other/repo:pull';
	my $tokenHandler = sub ($c) {
		my $path = $c->req->url->path->to_string;
		if ($path eq '/token') {
			my @scopes = @{ $c->req->url->query->every_param('scope') };
			return respond($c, 401, '{"errors":[]}') if grep { /bad/ } @scopes;
			return respond($c, 401, '{"errors":[]}') unless ($c->req->headers->authorization // '') eq 'Basic ' . b64_encode('user:pass', '');
			return respond($c, 200, encode_json({ (grep { /alt/ } @scopes) ? (access_token => 'tok') : (token => 'tok') }), 'Content-Type' => 'application/json');
		}
		my ($repo) = $path =~ m{^/v2/(.+)/manifests/};
		my $scopeParam = $repo eq 'au/repo' ? $scope : "repository:$repo:push";
		return respond($c, 401, '', 'WWW-Authenticate' => qq{Bearer realm="http://$hostPort/token",service="registry",scope="$scopeParam"}) unless ($c->req->headers->authorization // '') eq 'Bearer tok';
		return respond($c, 400, 'bad request') if $c->req->url->path->to_string =~ m{/status400$};
		return respond($c, 500, 'oops') if $c->req->url->path->to_string =~ m{/flaky$} && hits(PUT => $c->req->url->path->to_string) <= 2;
		respond($c, 201, '', 'Docker-Content-Digest' => digest_of('sha256', 'pushed'));
	};
	$handler = $tokenHandler;

	reset_state();
	my $r = settle($registry->authenticated_registry_req_p(PUT => ref_for('au/repo:tag'), $scope, 'manifests/one', 'application/json', '{}'));
	is $r->{err}, undef, 'auth: no error';
	is $r->{ok}[0]->res->code, 201, 'auth: the request worked';
	is hits(PUT => '/v2/au/repo/manifests/one'), 2, 'auth: unauthenticated request, then the retry with a token';
	is hits(GET => '/token'), 1, 'auth: one token request';
	my ($tokenRequest) = grep { $_->{key} eq 'GET /token' } @requests;
	is_deeply $tokenRequest->{query}->every_param('scope'), [ 'repository:au/repo:push', 'repository:other/repo:pull' ], 'auth: scopes are separate "scope" parameters';
	is $tokenRequest->{query}->param('service'), 'registry', 'auth: service is passed along';
	is $tokenRequest->{headers}->authorization, 'Basic ' . b64_encode('user:pass', ''), 'auth: token request uses credentials from config.json';

	reset_state();
	$r = settle($registry->authenticated_registry_req_p(PUT => ref_for('au/repo:tag'), $scope, 'manifests/two', 'application/json', '{}'));
	is $r->{ok}[0]->res->code, 201, 'auth (cached token): the request worked';
	is hits(PUT => '/v2/au/repo/manifests/two'), 1, 'auth (cached token): no unauthenticated request';
	is hits(GET => '/token'), 0, 'auth (cached token): no token request';

	# tokens are per-registry *and* per-scope
	reset_state();
	$r = settle($registry->authenticated_registry_req_p(PUT => ref_for('au/other:tag'), 'repository:au/other:push', 'manifests/three', 'application/json', '{}'));
	is $r->{ok}[0]->res->code, 201, 'auth (new scope): the request worked';
	is hits(GET => '/token'), 1, 'auth (new scope): needs its own token';

	# "access_token" is just as good as "token"
	reset_state();
	$r = settle($registry->authenticated_registry_req_p(PUT => ref_for('au/alt:tag'), 'repository:au/alt:push', 'manifests/four', 'application/json', '{}'));
	is $r->{err}, undef, 'auth (access_token): no error';
	is $r->{ok}[0]->res->code, 201, 'auth (access_token): the request worked';

	# a rejected credential is "fatal"
	reset_state();
	$r = settle($registry->authenticated_registry_req_p(PUT => ref_for('au/bad:tag'), 'repository:au/bad:push', 'manifests/five', 'application/json', '{}'));
	isa_ok $r->{err}, 'Bashbrew::Error', 'auth (bad credentials): error';
	ok $r->{err}->is_fatal, 'auth (bad credentials): fatal';
	like "$r->{err}", qr/registry authentication error/, 'auth (bad credentials): right message';

	# missing credentials are "fatal" too
	$writeConfig->('example.com' => 'user:pass');
	reset_state();
	$r = settle($registry->authenticated_registry_req_p(PUT => ref_for('au/nocreds:tag'), 'repository:au/nocreds:push', 'manifests/six', 'application/json', '{}'));
	isa_ok $r->{err}, 'Bashbrew::Error', 'auth (no credentials): error';
	ok $r->{err}->is_fatal, 'auth (no credentials): fatal';
	like "$r->{err}", qr/failed to find credentials for "\Q$hostPort\E"/, 'auth (no credentials): right message';
	$writeConfig->($hostPort => 'user:pass');

	# errors do not leak tokens
	reset_state();
	$r = settle($registry->authenticated_registry_req_p(PUT => ref_for('au/repo:status400'), $scope, 'manifests/status400', 'application/json', '{}'));
	like $r->{err}, qr/^registry request error \('manifests\/status400'\): 400 -- Bad Request/, 'auth (400): right error';
	like $r->{err}, qr/Authorization: REDACTED/, 'auth (400): authorization is redacted';
	unlike $r->{err}, qr/Bearer tok/, 'auth (400): token does not leak';
	is hits(PUT => '/v2/au/repo/manifests/status400'), 1, 'auth (400): not retried';

	# 5xx is retried
	reset_state();
	$r = settle($registry->authenticated_registry_req_p(PUT => ref_for('au/repo:flaky'), $scope, 'manifests/flaky', 'application/json', '{}'));
	is $r->{err}, undef, 'auth (5xx then success): no error';
	is hits(PUT => '/v2/au/repo/manifests/flaky'), 3, 'auth (5xx then success): three requests';
	is scalar(@notices), 2, 'auth (5xx then success): two notices';

	# connection failures are retried, then reported
	reset_state();
	$r = settle($registry->authenticated_registry_req_p(PUT => Bashbrew::RemoteImageRef->new("127.0.0.1:$deadPort/au/refused:tag"), 'repository:au/refused:push', 'manifests/seven', 'application/json', '{}'));
	isa_ok $r->{err}, 'Bashbrew::Error', 'auth (connection refused): error';
	like "$r->{err}", qr/^registry request error \('manifests\/seven'\): /, 'auth (connection refused): right message';
	is scalar(@notices), 3, 'auth (connection refused): retried';
}

done_testing();
