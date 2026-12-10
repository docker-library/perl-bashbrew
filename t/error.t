use Mojo::Base -strict;

use Test::More;

require_ok('Bashbrew::Error');

# levels
my $tag = Bashbrew::Error->tag('tag-level problem');
isa_ok $tag, 'Mojo::Exception';
is $tag->level, 'tag', 'tag level';
ok !$tag->is_fatal, 'tag level is not fatal';
like "$tag", qr/^tag-level problem at \S+error\.t line \d+\.$/, 'stringification includes where it was raised';

my $fatal = Bashbrew::Error->fatal('fatal problem');
is $fatal->level, 'fatal', 'fatal level';
ok $fatal->is_fatal, 'fatal level is fatal';

# round trip through "die"
my $caught;
eval { die Bashbrew::Error->fatal('thrown'); 1 } or $caught = $@;
isa_ok $caught, 'Bashbrew::Error';
ok $caught->is_fatal, 'level survives "die"';

# wrap
my $wrapped = Bashbrew::Error->wrap($fatal, 'pushing foo:bar');
is $wrapped->level, 'fatal', 'wrap keeps the level of a Bashbrew::Error';
like "$wrapped", qr/^pushing foo:bar: fatal problem at /, 'wrap prepends context to a Bashbrew::Error';
$wrapped = Bashbrew::Error->wrap($wrapped, 'arch amd64');
like "$wrapped", qr/^arch amd64: pushing foo:bar: fatal problem at /, 'wrap nests';

$wrapped = Bashbrew::Error->wrap("plain string at somewhere line 1.\n", 'pushing foo:bar');
isa_ok $wrapped, 'Bashbrew::Error';
is $wrapped->level, 'tag', 'wrap defaults plain strings to the "tag" level';
is "$wrapped", "pushing foo:bar: plain string at somewhere line 1.\n", 'wrap prepends context to a plain string';

$wrapped = Bashbrew::Error->wrap(Mojo::Exception->new('some other exception'), 'ctx');
is $wrapped->level, 'tag', 'wrap defaults other exception objects to the "tag" level';
like "$wrapped", qr/^ctx: some other exception/, 'wrap prepends context to other exception objects';

done_testing();
