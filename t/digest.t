use Mojo::Base -strict;

use Test::More;

require_ok('Bashbrew::Digest');
Bashbrew::Digest->import(qw( digest_of digest_parse digest_verify ));

my $sha256Empty = 'sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';
my $sha512Empty = 'sha512:cf83e1357eefb8bdf1542850d66d8007d620e4050b5715dc83f4a921d36ce9ce47d0d13c5d85f2b0ff8318d2877eec2f63b931bd47417a81a538327af927da3e';
my $sha256Abc = 'sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';

# digest_of
is digest_of('sha256', ''), $sha256Empty, 'sha256 of the empty string';
is digest_of('sha512', ''), $sha512Empty, 'sha512 of the empty string';
is digest_of('sha256', 'abc'), $sha256Abc, 'sha256 of "abc"';
ok !eval { digest_of('sha384', ''); 1 }, 'sha384 is intentionally unsupported';
like $@, qr/unsupported digest algorithm/, 'sha384 error mentions the algorithm';

# digest_parse
is_deeply [ digest_parse($sha256Empty) ], [ 'sha256', 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855' ], 'parse sha256';
is_deeply [ digest_parse($sha512Empty) ], [ 'sha512', substr($sha512Empty, length 'sha512:') ], 'parse sha512';
my %invalid = (
	'undefined' =>                       undef,
	'empty' =>                           '',
	'no algorithm' =>                    ':e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
	'no hex' =>                          'sha256:',
	'no colon' =>                        'sha256e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
	'uppercase hex' =>                   'sha256:E3B0C44298FC1C149AFBF4C8996FB92427AE41E4649B934CA495991B7852B855',
	'non-hex' =>                         'sha256:g3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
	'sha256 too short' =>                'sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b85',
	'sha256 too long' =>                 'sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b8550',
	'sha512 with sha256 length' =>       'sha512:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
	'trailing newline' =>                "$sha256Empty\n",
	'unsupported algorithm' =>           'blake3:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
	'sha384' =>                          'sha384:' . ('f' x 96),
	'path traversal' =>                  'sha256:../../../etc/passwd',
	'query injection' =>                 "$sha256Empty&from=other/repo",
);
for my $name (sort keys %invalid) {
	ok !eval { digest_parse($invalid{$name}); 1 }, "parse rejects: $name";
}

# digest_verify
ok digest_verify($sha256Empty, ''), 'verify sha256 (match)';
ok digest_verify($sha512Empty, ''), 'verify sha512 (match)';
ok digest_verify($sha256Abc, 'abc'), 'verify sha256 "abc" (match)';
ok !digest_verify($sha256Abc, 'abd'), 'verify sha256 (mismatch)';
ok !digest_verify($sha512Empty, 'abc'), 'verify sha512 (mismatch)';
ok !eval { digest_verify('sha256:nope', ''); 1 }, 'verify dies on a malformed digest';

done_testing();
