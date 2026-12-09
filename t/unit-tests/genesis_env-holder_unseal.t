#!/usr/bin/env perl
# A vault whose unseal keys are held by people, and not stored anywhere a
# machine can read them, is unsealed after a deploy by those people.
#
# When _pre_deploy finds no stored keys, it marks the deploy for its key
# holders.  After BOSH, if any node of the secrets vault is sealed, Genesis
# reads the threshold from that node's sys/seal-status, asks for exactly
# that many shares with prompt_for_password, registers each one with the
# logger the moment it is typed, unseals every node through the path that
# stored keys take, and then lets the shares go.  All of that happens before
# the exodus write, which needs the vault open.
use strict;
use warnings;
no warnings 'once';

use lib 't';
use lib 'lib';
use helper;
use TraceCapture;
use Test::More;
use Test::Exception;
use JSON::PP qw/encode_json decode_json/;

use_ok 'Genesis::Env';
use Genesis;
use Service::Vault;

$ENV{GENESIS_OUTPUT_COLUMNS} = 200;
$ENV{NOCOLOR} = 1;

my @SHARES = map {fake_secret("holder-share-$_")} 1..5;
my @NODES  = qw/10.0.0.5:443 10.0.0.6:443 10.0.0.7:443/;

# A stand-in cluster.  Each node is sealed until it has been given its
# threshold of shares from @SHARES in one round, and the first node to open
# becomes the active one.  The single-target `safe unseal` opens the target
# node the same way, from the keys it is handed on stdin.
sub cluster {
	my (%opts) = @_;
	my %nodes = map {$_ => {sealed => 1, t => $opts{threshold}, given => []}} @{$opts{nodes}};
	$nodes{$_}{sealed} = 0 for @{$opts{open} // []};
	return \%nodes;
}

sub state_of {
	my ($node) = @_;
	return {
		sealed   => $node->{sealed} ? JSON::PP::true : JSON::PP::false,
		t        => $node->{t},
		n        => 5,
		progress => scalar(@{$node->{given}}),
		type     => 'shamir',
	};
}

sub give {
	my ($node, $key) = @_;
	my %good = map {$_ => 1} @SHARES;
	push @{$node->{given}}, $key;
	if (@{$node->{given}} >= $node->{t}) {
		my $ok = !grep {!$good{$_}} @{$node->{given}};
		$node->{given} = [];
		return {errors => ['unseal failed, invalid key']} unless $ok;
		$node->{sealed} = 0;
	}
	return state_of($node);
}

# Runs _ensure_vault_ready_for_exodus against the stand-in cluster, with
# the holders' answers queued in @answers and a terminal present unless
# told otherwise.  Hands back what happened.
sub after_deploy {
	my (%opts) = @_;
	my $nodes   = $opts{cluster};
	my @answers = @{$opts{answers} // []};
	my $target  = $opts{target} // $NODES[0];
	my $vault = Service::Vault->new('https://'.($target =~ s/:443$//r), 'ops', 1, '', $opts{strongbox} // 0, '/secret/');

	my $env = bless {__vault => $vault}, 'Genesis::Env';
	$env->{deployment_state}{secrets_vault_nodes} = $opts{nodes} // [@NODES];
	$env->{deployment_state}{unseal_keys_from_holders} = 1 unless $opts{keys_stored};
	$vault->{unseal_keys} = [@SHARES[0..2]] if $opts{keys_stored};

	my (@prompts, @handed, %registered_at_prompt, $keys_during_unseal);
	my ($log, $stderr, $stdout);
	my ($rc, $died);
	{
		no warnings 'redefine';
		local *Genesis::Env::vault = sub { $_[0]->{__vault} };
		local *Genesis::Env::name  = sub { 'lab-openbao' };
		local *Genesis::Env::type  = sub { 'openbao' };
		local *Genesis::Env::in_controlling_terminal = sub { $opts{terminal} // 1 };
		local *Genesis::Env::prompt_for_password = sub {
			my ($label) = @_;
			# Everything typed so far must already be scrubbed from the logs.
			$registered_at_prompt{$_} = exists($Genesis::Log::SECRETS{$_}) for grep {defined} map {$_->[1]} @prompts;
			my $answer = shift(@answers);
			push @prompts, [$label, $answer];
			return $answer;
		};
		my $clock = 1000;
		local *Service::Vault::_now = sub { $clock };
		local *Service::Vault::_pause = sub { $clock += $_[1] };
		local *Service::Vault::_node_request = sub {
			my ($self, $node, $method, $path, $payload) = @_;
			my $n = $nodes->{$node} or return wantarray ? (undef, 'unreachable') : undef;
			my $reply;
			if ($path eq 'sys/seal-status') {
				$reply = state_of($n);
			} elsif ($path eq 'sys/unseal' && $payload->{reset}) {
				$n->{given} = [];
				$reply = state_of($n);
			} elsif ($path eq 'sys/unseal') {
				$keys_during_unseal //= [@{$self->{unseal_keys} // []}];
				$reply = give($n, $payload->{key});
			} elsif ($path eq 'sys/health') {
				my ($active) = grep {!$nodes->{$_}{sealed}} sort keys %$nodes;
				$reply = {sealed => $n->{sealed} ? JSON::PP::true : JSON::PP::false,
					standby => (defined($active) && $active eq $node) ? JSON::PP::false : JSON::PP::true};
			}
			return wantarray ? ($reply, undef) : $reply;
		};
		local *Service::Vault::status = sub {
			my $n = $nodes->{$target};
			return $n->{sealed} ? 'sealed' : 'ok';
		};
		local *Service::Vault::query = sub {
			my ($self, @args) = @_;
			my $o = ref($args[0]) eq 'HASH' ? shift(@args) : {};
			my $n = $nodes->{$target};
			if (grep {$_ eq 'unseal'} @args) {
				my @keys = grep {length} split(/\n/, $o->{stdin} // '');
				push @handed, [@keys];
				$keys_during_unseal //= [@{$self->{unseal_keys} // []}];
				give($n, $_) for @keys[0 .. $n->{t} - 1];
				return $n->{sealed} ? ('unseal failed', 1, '') : ('Vault is now unsealed', 0, '');
			}
			return (encode_json(state_of($n)), $n->{sealed} ? 2 : 0, '') if grep {$_ eq 'status'} @args;
			return ('', 1, '');
		};
		($log, $stderr, $stdout) = capture_trace {
			$rc = eval {$env->_ensure_vault_ready_for_exodus($opts{noprompt} // 0)};
			$died = $@;
		};
	}
	return {
		rc => $rc, died => $died, prompts => \@prompts, handed => \@handed,
		registered => \%registered_at_prompt, keys_during_unseal => $keys_during_unseal,
		keys_after => $vault->{unseal_keys}, log => $log, terminal => $stderr.$stdout,
	};
}

sub mentions_a_share {
	my ($text) = @_;
	return scalar grep {index($text // '', $_) >= 0} @SHARES;
}

subtest 'a sealed cluster asks for exactly the threshold its seal status reports' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 2);
	my $got = after_deploy(cluster => $nodes, answers => [@SHARES[0..1]]);
	is($got->{died}, '', 'nothing bails');
	is($got->{rc}, 1, 'the vault is ready for the exodus write');
	is(scalar(@{$got->{prompts}}), 2, 'two shares are asked for, which is the threshold, not three');
	like($got->{prompts}[0][0], qr/1 of 2/, 'each prompt says which share it wants');
	like($got->{prompts}[1][0], qr/2 of 2/, 'and how many there are');
	ok(!(grep {$_->{sealed}} values %$nodes), 'every node of the cluster is unsealed');
	is_deeply($got->{keys_during_unseal}, [@SHARES[0..1]], 'with the shares the holders typed');
	ok(!@{$got->{keys_after} // []}, 'and the shares are let go afterwards');
	ok($got->{registered}{$SHARES[0]}, 'the first share was registered with the logger as soon as it was typed');
	ok(!mentions_a_share($got->{log}.$got->{terminal}), 'no share reaches the trace or the terminal');
	like($got->{terminal}, qr/key holders/i, 'the operator is told why the shares are wanted');
};

subtest 'a threshold of four asks for four' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 4);
	my $got = after_deploy(cluster => $nodes, answers => [@SHARES[0..3]]);
	is(scalar(@{$got->{prompts}}), 4, 'four shares are asked for');
	ok($got->{registered}{$_}, 'each share was registered with the logger before the next prompt') for @SHARES[0..2];
	ok(!(grep {$_->{sealed}} values %$nodes), 'and every node is unsealed');
	is($got->{rc}, 1, 'the vault is ready');
};

subtest 'one sealed node behind an unsealed target is enough to ask' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 3, open => [$NODES[0]]);
	my $got = after_deploy(cluster => $nodes, answers => [@SHARES[0..2]]);
	is(scalar(@{$got->{prompts}}), 3, 'the holders are asked, though the target answers ok');
	ok(!(grep {$_->{sealed}} values %$nodes), 'and the sealed nodes are unsealed');
};

subtest 'a single-node vault goes through safe unseal' => sub {
	my $nodes = cluster(nodes => [$NODES[0]], threshold => 3);
	my $got = after_deploy(cluster => $nodes, nodes => [], answers => [@SHARES[0..2]]);
	is(scalar(@{$got->{prompts}}), 3, 'three shares are asked for');
	is(scalar(@{$got->{handed}}), 1, 'safe unseal runs once');
	is(scalar(@{$got->{handed}[0]}), 3, 'and is handed the three shares');
	is($got->{rc}, 1, 'the vault is ready');
	ok(!@{$got->{keys_after} // []}, 'and the shares are let go afterwards');
};

subtest 'a repeated share is asked for again' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 2);
	my $got = after_deploy(cluster => $nodes, answers => [$SHARES[0], $SHARES[0], $SHARES[1]]);
	is(scalar(@{$got->{prompts}}), 3, 'a third prompt replaces the repeated share');
	like($got->{terminal}, qr/already/i, 'and the holder is told why');
	ok(!(grep {$_->{sealed}} values %$nodes), 'and every node is unsealed');
};

subtest 'an empty answer stops the asking and leaves the vault sealed' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 3);
	my $got = after_deploy(cluster => $nodes, answers => [$SHARES[0], ''], noprompt => 1);
	is(scalar(@{$got->{prompts}}), 2, 'no further share is asked for');
	ok(!(grep {!$_->{sealed}} values %$nodes), 'no node is unsealed with a partial set');
	like($got->{died}, qr/re-run this deploy/i, 'and the deploy ends as any other sealed vault does');
	ok(!@{$got->{keys_after} // []}, 'holding no share');
	ok(!mentions_a_share($got->{log}.$got->{terminal}.$got->{died}), 'and showing none');
};

subtest 'stored keys are used as before, with no prompt' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 3);
	my $got = after_deploy(cluster => $nodes, keys_stored => 1);
	is(scalar(@{$got->{prompts}}), 0, 'nobody is asked');
	ok(!(grep {$_->{sealed}} values %$nodes), 'and the stored keys unseal every node');
};

subtest 'nothing is asked when no node is sealed' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 3, open => [@NODES]);
	my $got = after_deploy(cluster => $nodes);
	is(scalar(@{$got->{prompts}}), 0, 'nobody is asked');
	is($got->{rc}, 1, 'and the vault is ready');
};

subtest 'nothing is asked without a terminal' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 3);
	my $got = after_deploy(cluster => $nodes, terminal => 0);
	is(scalar(@{$got->{prompts}}), 0, 'nobody is asked');
	like($got->{died}, qr/re-run this deploy/i, 'and the sealed vault ends the deploy as before');
};

done_testing;
