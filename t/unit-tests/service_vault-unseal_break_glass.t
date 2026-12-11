#!/usr/bin/env perl
# BREAK GLASS.  Genesis unseals the secrets vault after a deploy that
# restarts it, with keys it read from that same vault before the deploy.
# Once the vault is sealed, the copy stored in it cannot be read, and the
# only copy left is the one in this process.  If the unseal then fails,
# every key is written to the trace log, in the clear, so that the operator
# can finish by hand; without it they can be locked out for good.
#
# These rows hold that in place.  The keys are logged when an unseal fails
# and only then, they are logged past the scrub that strikes them from
# every other entry, and what goes back to the caller still has them struck.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use TraceCapture;
use Test::More;
use File::Temp qw/tempdir/;

use Genesis;
use Service::Vault;

my $dir = tempdir(CLEANUP => 1);
mkdir "$dir/bin";
put_file("$dir/bin/safe", 0755, <<'EOS');
#!/bin/bash
if [[ $1 == vault && -n $FAKE_STATUS ]]; then
	printf '%s\n' "$FAKE_STATUS"
	exit 2
fi
[[ -n $FAKE_ERR ]] && printf '%s\n' "$FAKE_ERR" >&2
exit ${FAKE_RC:-0}
EOS
$ENV{PATH} = "$dir/bin:$ENV{PATH}";

my @keys = map {fake_secret("unseal-key-$_")} 1..5;

our ($TYPED, $REFETCHED) = (0, 0);
sub vault {
	my $vault = bless({url => 'https://10.0.0.5', name => 'fake', unseal_keys => [@keys]}, 'Service::Vault');
	$vault->hold_typed_unseal_keys(@keys) if $TYPED;
	if ($REFETCHED) {
		# The same object later reads stored keys, which are the last copy.
		no warnings qw/redefine once/;
		local *Service::Vault::get = sub { return {map {("key".($_ + 1) => $keys[$_])} 0..$#keys} };
		local *Test::BreakGlassEnv::secrets_mount = sub { '/secret/' };
		use warnings qw/redefine once/;
		$vault->fetch_unseal_keys(bless({}, 'Test::BreakGlassEnv'));
	}
	return $vault;
}

# Runs an unseal against a safe that exits $rc, with the keys registered
# as fetch_unseal_keys registers them, and gives back what unseal returned
# and what reached the trace log and the terminal.
sub unseal_with {
	my (%said) = @_;
	local $ENV{FAKE_RC}  = $said{rc} // 0;
	local $ENV{FAKE_ERR} = $said{err} // '';
	local $ENV{FAKE_STATUS} = $said{status} // '';
	no warnings qw/redefine once/;
	local *Service::Vault::_pause = sub { };
	local *Service::Vault::_strongbox_unseal_caveat = sub { () };
	use warnings qw/redefine once/;
	my @got;
	my ($log, $stderr, $stdout) = capture_trace {
		Genesis::Log::register_secret($_, 'vault-unseal-key') for @keys;
		@got = vault->unseal;
	};
	return (\@got, $log, $stderr.$stdout);
}

subtest 'a failed unseal writes every key to the trace log, in the clear' => sub {
	my ($got, $log, $terminal) = unseal_with(rc => 1, err => "!! unseal failed with $keys[0]");
	is($got->[1], 1, 'the unseal is reported as failed');
	for my $i (0..$#keys) {
		like($log, qr/\Q$keys[$i]\E/, sprintf('key %d is in the trace log, unscrubbed', $i + 1));
	}
	like($log, qr/Failed to unseal vault cluster at https:\/\/10\.0\.0\.5 - all available keys/,
		'under the line that says the unseal failed');
	unlike($got->[2], qr/\Q$keys[0]\E/, 'what goes back to the caller still has a key safe echoed struck out');
	unlike($terminal, qr/\Q$_\E/, 'and no key is shown on the terminal') for @keys[0, 4];
};

# Holding fewer stored keys than the vault's threshold is refused before
# safe runs, and the unseal has failed all the same.  The keys are still
# the last copy, so they are logged as for any other failed unseal.
subtest 'fewer stored keys than the threshold writes every key to the trace log' => sub {
	my ($got, $log, $terminal) = unseal_with(status => '{"sealed":true,"t":6,"n":6}');
	is($got->[1], 1, 'the unseal is reported as failed');
	like($got->[2], qr/needs 6 unseal keys, but only 5/, 'because the vault needs more keys than are held');
	like($log, qr/\Q$_\E/, 'the key is in the trace log, unscrubbed') for @keys;
	like($log, qr/Failed to unseal vault cluster at https:\/\/10\.0\.0\.5 - all available keys/,
		'under the line that says the unseal failed');
	unlike($terminal, qr/\Q$_\E/, 'and no key is shown on the terminal') for @keys[0, 4];
};

subtest 'an unseal that works logs no key' => sub {
	my ($got, $log, $terminal) = unseal_with(rc => 0);
	is($got->[1], 0, 'the unseal is reported as done');
	unlike($log.$terminal, qr/\Q$_\E/, 'no key is logged or shown') for @keys[0, 4];
};

# A Raft cluster is unsealed node by node, through each node's own API,
# and it is no more use short of a quorum than a single vault that stayed
# sealed.  The same keys are the only copy left, so the same rule holds.
sub unseal_cluster_with {
	my (@unsealed) = @_;
	my @nodes = map {"10.0.0.$_"} 5 .. 4 + @unsealed;
	my %opens; @opens{@nodes} = @unsealed;
	no warnings qw/redefine once/;
	local *Service::Vault::unseal_nodes = sub {
		my ($self, $pass, @asked) = @_;
		return map {{address => $_, unsealed => $opens{$_}, message => $opens{$_} ? 'unsealed' : 'still sealed'}} @asked;
	};
	local *Service::Vault::wait_for_active_node = sub { $nodes[0] };
	local *Service::Vault::_pause = sub { };
	use warnings qw/redefine once/;
	my $outcome;
	my ($log, $stderr, $stdout) = capture_trace {
		Genesis::Log::register_secret($_, 'vault-unseal-key') for @keys;
		$outcome = vault->unseal_cluster(0, @nodes);
	};
	return ($outcome, $log, $stderr.$stdout);
}

subtest 'a cluster unseal that falls short of a quorum writes every key to the trace log' => sub {
	my ($outcome, $log, $terminal) = unseal_cluster_with(1, 0, 0);
	is($outcome->{open}, 1, 'one node of three opened');
	is($outcome->{quorum}, 2, 'where a quorum needs two');
	for my $i (0..$#keys) {
		like($log, qr/\Q$keys[$i]\E/, sprintf('key %d is in the trace log, unscrubbed', $i + 1));
	}
	like($log, qr/Only 1 of 3 nodes unsealed, short of the 2 a quorum needs.*all available keys/s,
		'under the line that says how far short it fell');
	unlike($terminal, qr/\Q$_\E/, 'and no key is shown on the terminal') for @keys[0, 4];
};

subtest 'a cluster unseal that reaches a quorum logs no key' => sub {
	my ($outcome, $log, $terminal) = unseal_cluster_with(1, 1, 0);
	is($outcome->{open}, 2, 'two nodes of three opened, which is a quorum');
	unlike($log.$terminal, qr/\Q$_\E/, 'no key is logged or shown') for @keys[0, 4];
};

# Shares that the key holders typed are not the only copy left: each
# holder still has theirs.  Writing them to a log file would only put a
# copy where the holders never meant one to be, so they are never logged.
subtest 'shares the key holders typed are never logged, even when the unseal fails' => sub {
	local $TYPED = 1;
	my ($got, $log, $terminal) = unseal_with(rc => 1, err => '!! unseal failed');
	is($got->[1], 1, 'the unseal is reported as failed');
	unlike($log.$terminal, qr/\Q$_\E/, 'no share is logged or shown') for @keys;
	like($log, qr/Failed to unseal vault cluster at https:\/\/10\.0\.0\.5.*typed\s+by\s+their\s+holders/s,
		'and the trace says why the shares are not there');

	my ($outcome, $cluster_log, $cluster_terminal) = unseal_cluster_with(1, 0, 0);
	is($outcome->{open}, 1, 'a cluster that falls short of a quorum');
	unlike($cluster_log.$cluster_terminal, qr/\Q$_\E/, 'logs no typed share either') for @keys;
};

subtest 'keys fetched after typed shares are logged again when the unseal fails' => sub {
	local ($TYPED, $REFETCHED) = (1, 1);
	my ($got, $log) = unseal_with(rc => 1, err => '!! unseal failed');
	is($got->[1], 1, 'the unseal is reported as failed');
	like($log, qr/\Q$_\E/, 'the stored key is in the trace log, unscrubbed') for @keys[0, 4];
};

done_testing;
