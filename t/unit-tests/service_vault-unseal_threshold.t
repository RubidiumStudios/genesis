#!/usr/bin/env perl
# safe unseal asks the vault how many keys it needs and reads that many.
#
# Genesis handed it the first three keys it held, whatever the vault's
# threshold was.  A vault that needs five could never be unsealed that
# way, and one that needs two was refused outright when fewer than three
# keys were held.  unseal now reads the threshold from the vault's seal
# status and hands safe exactly that many keys, falling back to three
# only when the vault does not say.
use strict;
use warnings;
no warnings 'once';

use lib 't';
use lib 'lib';
use helper;
use Test::More;
use JSON::PP qw/encode_json/;

use_ok 'Service::Vault';

$ENV{GENESIS_OUTPUT_COLUMNS} = 200;
$ENV{NOCOLOR} = 1;

my @KEYS = map {"threshold-test-key-$_"} 1..5;

# Runs unseal against a stand-in safe.  `safe vault status -format=json`
# answers with $status (a hashref, or a plain string that is not JSON),
# and `safe unseal` records the lines it was handed on stdin.
sub unseal_with {
	my (%args) = @_;
	my $vault = Service::Vault->new('https://10.0.0.5', 'ops', 1, '', 1, '/secret/');
	$vault->{unseal_keys} = [@{$args{keys} // \@KEYS}];
	$vault->hold_typed_unseal_keys(@{$args{keys} // \@KEYS}) if $args{typed};

	my (@handed, @asked);
	no warnings 'redefine';
	local *Service::Vault::_pause = sub { };
	local *Service::Vault::query = sub {
		my ($self, @args) = @_;
		my $opts = ref($args[0]) eq 'HASH' ? shift(@args) : {};
		push @asked, join(' ', grep {!ref($_)} @args);
		if (grep {$_ eq 'unseal'} @args) {
			push @handed, [grep {length} split(/\n/, $opts->{stdin} // '')];
			return ('Vault is now unsealed', 0, '');
		}
		if (grep {$_ eq 'status'} @args) {
			my $status = $args{status};
			return (ref($status) ? encode_json($status) : ($status // ''), $args{status_rc} // 2, '');
		}
		return ('', 1, 'unexpected safe command');
	};
	use warnings 'redefine';

	my @result = $vault->unseal;
	return (\@result, \@handed, \@asked);
}

subtest 'a vault that needs five keys is handed five' => sub {
	my ($result, $handed) = unseal_with(status => {sealed => JSON::PP::true, t => 5, n => 5});
	is($result->[1], 0, 'the unseal succeeds');
	is(scalar(@$handed), 1, 'safe unseal ran once');
	is_deeply($handed->[0], [@KEYS[0..4]], 'with all five keys, in order');
};

subtest 'a vault that needs two keys is handed two' => sub {
	my ($result, $handed) = unseal_with(status => {sealed => JSON::PP::true, t => 2, n => 3});
	is($result->[1], 0, 'the unseal succeeds');
	is_deeply($handed->[0], [@KEYS[0..1]], 'with the first two keys only');
};

subtest 'two keys are enough for a vault whose threshold is two' => sub {
	my ($result, $handed) = unseal_with(
		keys => [@KEYS[0..1]], status => {sealed => JSON::PP::true, t => 2, n => 2},
	);
	is($result->[1], 0, 'the unseal is not refused for holding fewer than three keys');
	is_deeply($handed->[0], [@KEYS[0..1]], 'and both keys are handed over');
};

subtest 'fewer keys than the threshold is refused before safe runs' => sub {
	my ($result, $handed) = unseal_with(
		keys => [@KEYS[0..2]], status => {sealed => JSON::PP::true, t => 4, n => 5},
	);
	ok($result->[1], 'the unseal fails');
	like($result->[2], qr/needs 4 .*only 3/i, 'naming the threshold and how many keys are held');
	is(scalar(@$handed), 0, 'and safe unseal never runs');
};

subtest 'a vault that does not state its threshold is handed three, as before' => sub {
	my ($result, $handed) = unseal_with(status => 'not json at all', status_rc => 1);
	is($result->[1], 0, 'the unseal succeeds');
	is_deeply($handed->[0], [@KEYS[0..2]], 'with the first three keys');
};

subtest 'an unseal with no keys says so plainly' => sub {
	my ($result, $handed) = unseal_with(keys => [], status => {sealed => JSON::PP::true, t => 3});
	ok($result->[1], 'the unseal fails');
	unlike($result->[2], qr/fetch_unseal_keys/, 'without naming an internal call');
	like($result->[2], qr/no unseal keys/i, 'saying that there are no unseal keys to use');
	is(scalar(@$handed), 0, 'and safe unseal never runs');
};

# fetch_unseal_keys runs before a deploy, while the vault still answers,
# so it can ask how many keys the vault needs rather than assume three.
sub fetch_with {
	my (%args) = @_;
	my $vault = Service::Vault->new('https://10.0.0.5', 'ops', 1, '', 1, '/secret/');
	my $env = bless {}, 'Test::ThresholdEnv';
	no warnings 'redefine';
	local *Test::ThresholdEnv::secrets_mount = sub { '/secret/' };
	local *Service::Vault::get = sub { return {map {("key".($_ + 1) => $args{keys}[$_])} 0 .. $#{$args{keys}}} };
	local *Service::Vault::query = sub {
		my ($self, @args) = @_;
		shift(@args) if ref($args[0]) eq 'HASH';
		return (ref($args{status}) ? encode_json($args{status}) : '', $args{status_rc} // 2, '')
			if grep {$_ eq 'status'} @args;
		return ('', 1, 'unexpected safe command');
	};
	use warnings 'redefine';
	return $vault->fetch_unseal_keys($env);
}

subtest 'two stored keys are fetched for a vault whose threshold is two' => sub {
	my ($ok, $message) = fetch_with(keys => [@KEYS[0..1]], status => {sealed => JSON::PP::false, t => 2, n => 3});
	ok($ok, 'the keys are enough');
};

subtest 'two stored keys are too few for a vault whose threshold is three' => sub {
	my ($ok, $message) = fetch_with(keys => [@KEYS[0..1]], status => {sealed => JSON::PP::false, t => 3, n => 5});
	ok(!$ok, 'the keys are refused');
	like($message, qr/Need at least 3, found 2/, 'naming the threshold and how many were found');
};

subtest 'two stored keys are too few when the vault does not state its threshold' => sub {
	my ($ok, $message) = fetch_with(keys => [@KEYS[0..1]], status => undef, status_rc => 1);
	ok(!$ok, 'the keys are refused');
	like($message, qr/Need at least 3, found 2/, 'since three is what the vault is taken to need');
};

# Three keys used to be taken as enough whatever the threshold was, so a
# vault that needs five passed the check before the deploy and was then
# left sealed after it.
for my $count (3, 4) {
	subtest "$count stored keys are too few for a vault whose threshold is five" => sub {
		my ($ok, $message, $why, $counts) = fetch_with(
			keys => [@KEYS[0 .. $count - 1]], status => {sealed => JSON::PP::false, t => 5, n => 5},
		);
		ok(!$ok, 'the keys are refused');
		like($message, qr/Need at least 5, found $count/, 'naming the threshold and how many were found');
		isnt($why // '', 'none', 'and not as though nothing were stored');
		is_deeply($counts, {needed => 5, found => $count, reported => 1}, 'with both numbers for the caller');
	};
}

subtest 'five stored keys are enough for a vault whose threshold is five' => sub {
	my ($ok) = fetch_with(keys => [@KEYS[0..4]], status => {sealed => JSON::PP::false, t => 5, n => 5});
	ok($ok, 'the keys are enough');
};

subtest 'three stored keys are enough when the vault does not state its threshold' => sub {
	my ($ok, $message, $why, $counts) = fetch_with(keys => [@KEYS[0..2]], status => undef, status_rc => 1);
	ok($ok, 'the keys are enough, since three is what the vault is taken to need');
};

subtest 'too few keys say when the threshold was assumed' => sub {
	my (undef, undef, undef, $counts) = fetch_with(keys => [@KEYS[0..1]], status => undef, status_rc => 1);
	is_deeply($counts, {needed => 3, found => 2, reported => 0}, 'the vault did not report the three');
};

# Typed shares were asked for by the threshold of the sealed node itself,
# so they are already the right number, and asking the target again could
# only get it wrong, for instance when that call fails for a moment.
subtest 'typed shares are handed over as they are, whatever the target says' => sub {
	my ($result, $handed, $asked) = unseal_with(
		keys => [@KEYS[0..1]], typed => 1, status => 'not json at all', status_rc => 1,
	);
	is($result->[1], 0, 'the unseal is not refused for holding fewer than three shares');
	is_deeply($handed->[0], [@KEYS[0..1]], 'both typed shares are handed over');
	ok(!(grep {/vault status/} @$asked), 'and the target is not asked for its threshold again');
};

subtest 'no key is ever an argument to safe' => sub {
	my (undef, undef, $asked) = unseal_with(status => {sealed => JSON::PP::true, t => 5});
	for my $key (@KEYS) {
		ok(!(grep {index($_, $key) >= 0} @$asked), "key $key is never on a command line");
	}
};

done_testing;
