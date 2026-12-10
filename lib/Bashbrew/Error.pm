package Bashbrew::Error;
use Mojo::Base 'Mojo::Exception', -signatures;

use Scalar::Util qw( blessed );

# a Mojo::Exception that also knows how bad it is (so whatever catches it can decide what to do)
# - "tag": this one tag cannot be processed (bad data, failed push, etc), so skip it and carry on (but still exit non-zero in the end)
# - "fatal": something is wrong enough that continuing is pointless, so stop starting new work
has level => 'tag';

sub tag ($class, $message) {
	return $class->new($message)->level('tag')->trace;
}
sub fatal ($class, $message) {
	return $class->new($message)->level('fatal')->trace;
}

sub is_fatal ($self) {
	return $self->level eq 'fatal';
}

# input: anything caught from "die" or a rejected promise (a string, or a Bashbrew::Error), and a short description of what we were doing at the time
# output: a Bashbrew::Error with that context prepended to the message (keeping the level if it already had one, otherwise "tag")
# (promise callbacks run from the event loop, so a plain stack trace is rarely useful -- context is what tells us where we were)
sub wrap ($class, $err, $context) {
	if (blessed($err) && $err->isa(__PACKAGE__)) {
		return $err->message($context . ': ' . $err->message);
	}
	return $class->new($context . ': ' . $err)->level('tag');
}

1;
