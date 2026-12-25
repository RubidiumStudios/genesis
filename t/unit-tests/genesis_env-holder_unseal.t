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

# What _pre_deploy needs around it, none of which matters here.
{
	package Test::FakeManifest;
	sub new { bless {}, shift }
	sub write_to { 1 }
	sub redacted { $_[0] }
	sub type { 'unredacted' }
}
{
	package Test::FakeManifestProvider;
	sub new { bless {}, shift }
	sub deployment { Test::FakeManifest->new }
}
{
	package Test::FakeKit;
	sub new { bless {}, shift }
	sub provides_service { $_[1] eq 'vault' }
}

# Runs _ensure_vault_ready_for_exodus against the stand-in cluster, with
# the holders' answers queued in @answers and a terminal present unless
# told otherwise.  With pre_deploy, _pre_deploy runs first against the
# stored keys given, and decides what the deploy is marked for, standing
# in for BOSH only when it lets the deploy go ahead.  Hands back what
# happened.
sub after_deploy {
	my (%opts) = @_;
	my $nodes   = $opts{cluster};
	my @answers = @{$opts{answers} // []};
	my $target  = $opts{target} // $NODES[0];
	my $vault = Service::Vault->new('https://'.($target =~ s/:443$//r), 'ops', 1, '', $opts{strongbox} // 0, '/secret/');

	my $env = bless {__vault => $vault}, 'Genesis::Env';
	unless ($opts{pre_deploy}) {
		$env->{deployment_state}{secrets_vault_nodes} = $opts{nodes} // [@NODES];
		$env->{deployment_state}{unseal_keys_from_holders} = 1 unless $opts{keys_stored};
		$vault->{unseal_keys} = [@SHARES[0..2]] if $opts{keys_stored};
	}

	my (@prompts, @handed, %registered_at_prompt, $keys_during_unseal, %caps, $deadline_of);
	my ($log, $stderr, $stdout);
	my ($rc, $died, $pre_died, $pre_state, $bosh_ran, $started, $finished);
	# A node BOSH has just restarted may not answer its first few seal-status
	# calls, and the target may not answer `safe vault status` either.
	my %silent;
	my $silent = sub {
		my ($who) = @_;
		my $calls = $silent{$who}++;
		# A node may also answer its first few calls and then stop.
		return 1 if $who ne 'target' && defined($opts{node_silent_after}) && $calls >= $opts{node_silent_after};
		my $for = $who eq 'target'
			? $opts{target_silent_for} // $opts{silent_for}
			: ($opts{silent_nodes} // {})->{$who} // $opts{node_silent_for} // $opts{silent_for};
		return ($calls < ($for // 0));
	};
	{
		no warnings 'redefine';
		local *Genesis::Env::vault = sub { $_[0]->{__vault} };
		local *Genesis::Env::kit   = sub { Test::FakeKit->new };
		local *Genesis::Env::manifest_lookup = sub {
			[{name => 'openbao', instances => scalar(keys %$nodes), networks => [
				{name => 'default', static_ips => [map {s/:443$//r} sort keys %$nodes]}
			]}]
		};
		local *Genesis::Env::manifest_provider = sub { Test::FakeManifestProvider->new };
		local *Genesis::Env::deployment_cache_path_lookup = sub { "/nonexistent/$_[1]" };
		local *Genesis::Env::vars_file = sub { undef };
		local *Genesis::Env::has_hook = sub { 0 };
		local *Genesis::Env::_reactions = sub { 0 };
		local *Genesis::Env::_deployment_may_affect_secrets_vault = sub { 1 };
		local *Genesis::Env::_stop_renewer_for_self_deploy = sub { 0 };
		local *Genesis::Env::secrets_mount = sub { '/secret/' };
		local *Service::Vault::get = sub { return {%{$opts{stored} // {}}} };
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
		$started = $clock;
		my $limit = $ENV{GENESIS_VAULT_LEADER_WAIT} // 90;
		$deadline_of = sub { $started + $limit };
		local *Service::Vault::_now = sub { $clock };
		local *Service::Vault::_pause = sub { $clock += $_[1] };
		local *Service::Vault::_node_request = sub {
			my ($self, $node, $method, $path, $payload, $max_time) = @_;
			my $n = $nodes->{$node} or return wantarray ? (undef, 'unreachable') : undef;
			my $reply;
			if ($path eq 'sys/seal-status' && $silent->($node)) {
				# A node that never answers holds each request for as long as
				# it is allowed, which is ten seconds unless capped.
				if ($opts{slow_silence}) {
					my $time = (defined($max_time) && $max_time > 0) ? $max_time : 10;
					push @{$caps{$node}}, [$time, $deadline_of->() - $clock];
					$clock += $time;
				}
				return wantarray ? (undef, 'connection refused') : undef;
			} elsif ($path eq 'sys/seal-status') {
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
			if (grep {$_ eq 'vault'} @args) {
				if ($silent->('target')) {
					# The engine's client gives up after VAULT_CLIENT_TIMEOUT,
					# which is sixty seconds unless set.
					if ($opts{slow_silence}) {
						my ($time) = (($o->{env} // {})->{VAULT_CLIENT_TIMEOUT} // '60s') =~ /^([0-9.]+)s?$/;
						push @{$caps{target}}, [$time, $deadline_of->() - $clock];
						$clock += $time;
					}
					return ('', 2, 'connection refused');
				}
				return (encode_json(state_of($n)), $n->{sealed} ? 2 : 0, '');
			}
			return (join("\n", map {
				sprintf("https://%s is %s", s/:443$//r, $nodes->{$_}{sealed} ? 'sealed' : 'unsealed')
			} sort keys %$nodes), 0, '') if grep {$_ eq 'status'} @args;
			return ('', 1, '');
		};
		($log, $stderr, $stdout) = capture_trace {
			if ($opts{pre_deploy}) {
				$pre_died = eval {
					$env->_pre_deploy(($opts{dry_run} ? ('dry-run' => 1) : ()), noprompt => $opts{noprompt} // 0); 1
				} ? '' : $@;
				$pre_state = {%{$env->{deployment_state} // {}}};
				# BOSH restarts the vault, and every node comes back sealed.  A dry
				# run ends before anything is restarted or unsealed.
				unless ($pre_died || $opts{dry_run}) {
					$bosh_ran = 1;
					$_->{sealed} = 1 for values %$nodes;
				}
			}
			unless ($pre_died || $opts{dry_run}) {
				$rc = eval {$env->_ensure_vault_ready_for_exodus($opts{noprompt} // 0)};
				$died = $@;
			}
			$finished = $clock;
		};
	}
	return {
		pre_died => $pre_died, pre_state => $pre_state, bosh_ran => $bosh_ran,
		rc => $rc, died => $died, prompts => \@prompts, handed => \@handed,
		registered => \%registered_at_prompt, keys_during_unseal => $keys_during_unseal,
		keys_after => $vault->{unseal_keys}, log => $log, terminal => $stderr.$stdout,
		waited => ($finished // 0) - ($started // 0), caps => \%caps,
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
	my $got = after_deploy(cluster => $nodes, answers => [$SHARES[0], '']);
	is(scalar(@{$got->{prompts}}), 2, 'no further share is asked for');
	ok(!(grep {!$_->{sealed}} values %$nodes), 'no node is unsealed with a partial set');
	is($got->{died}, '', 'nothing bails while a terminal is there');
	is($got->{rc}, 0, 'and the vault is reported not ready, as after any deploy that leaves it sealed');
	ok(!@{$got->{keys_after} // []}, 'holding no share');
	ok(!mentions_a_share($got->{log}.$got->{terminal}.$got->{died}), 'and showing none');
};

# Once the holders decline, no key can arrive, so there is nothing to wait
# for and nothing to try.
subtest 'declining on a cluster ends the unsealing without waiting out the bound' => sub {
	local $ENV{GENESIS_VAULT_LEADER_WAIT} = 60;
	my $nodes = cluster(nodes => [@NODES], threshold => 3);
	my $got = after_deploy(cluster => $nodes, answers => ['']);
	is(scalar(@{$got->{prompts}}), 1, 'the asking stops at the empty answer');
	cmp_ok($got->{waited}, '<', 10, 'and nothing waits for keys that cannot arrive');
	is($got->{rc}, 0, 'the vault is reported not ready');
	unlike($got->{terminal}, qr/fetch_unseal_keys|no unseal keys were fetched/, 'and nothing speaks of fetching keys');
};

subtest 'declining on a single node gives no misleading error' => sub {
	my $nodes = cluster(nodes => [$NODES[0]], threshold => 3);
	my $got = after_deploy(cluster => $nodes, nodes => [], answers => ['']);
	is(scalar(@{$got->{prompts}}), 1, 'the asking stops at the empty answer');
	is(scalar(@{$got->{handed}}), 0, 'safe unseal never runs');
	unlike($got->{terminal}, qr/fetch_unseal_keys/, 'and nothing says that fetch_unseal_keys must be called');
	is($got->{rc}, 0, 'the vault is reported not ready');
};

subtest 'a sealed vault that reports no threshold is not unsealed with nothing' => sub {
	local $ENV{GENESIS_VAULT_LEADER_WAIT} = 60;
	my $nodes = cluster(nodes => [@NODES], threshold => 0);
	my $got = after_deploy(cluster => $nodes, answers => [@SHARES[0..2]]);
	is(scalar(@{$got->{prompts}}), 0, 'nobody is asked');
	like($got->{terminal}, qr/did not report how many/i, 'the operator is told why');
	cmp_ok($got->{waited}, '<', 10, 'and nothing waits for keys that cannot arrive');
	is($got->{rc}, 0, 'the vault is reported not ready');
};

# A share that is well formed but wrong is found out only once the vault
# has the threshold, and nobody can tell which share it was.  While the
# terminal is still there, the key holders may enter their shares again,
# a bounded number of times, rather than leave the vault sealed.
my @WRONG = map {fake_secret("wrong-share-$_")} 1..2;

subtest 'a wrong share on a cluster lets the key holders enter their shares again' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 2);
	my $got = after_deploy(cluster => $nodes, answers => [$WRONG[0], $SHARES[1], $SHARES[0], $SHARES[1]]);
	is($got->{died}, '', 'nothing bails');
	is(scalar(@{$got->{prompts}}), 4, 'the threshold of shares is asked for a second time');
	like($got->{terminal}, qr/still sealed.*again/is, 'and the holders are told why');
	like($got->{terminal}, qr/turned it down, so at least one of them was wrong/is,
		'which is that a node judged the full set and turned it down');
	cmp_ok($got->{waited}, '<', 30, 'and they are asked without waiting out the bound first');
	ok(!(grep {$_->{sealed}} values %$nodes), 'every node is unsealed with the second set');
	is($got->{rc}, 1, 'the vault is ready for the exodus write');
	ok(!@{$got->{keys_after} // []}, 'and no share is held afterwards');
	my $seen = $got->{log}.$got->{terminal};
	ok(!mentions_a_share($seen) && !(grep {index($seen, $_) >= 0} @WRONG), 'no share, right or wrong, reaches the trace or the terminal');
};

subtest 'a wrong share on a single node lets the key holders enter their shares again' => sub {
	my $nodes = cluster(nodes => [$NODES[0]], threshold => 2);
	my $got = after_deploy(cluster => $nodes, nodes => [], answers => [$WRONG[0], $SHARES[1], $SHARES[0], $SHARES[1]]);
	is(scalar(@{$got->{prompts}}), 4, 'the threshold of shares is asked for a second time');
	is($got->{rc}, 1, 'and the vault is ready');
	is_deeply($got->{handed}[-1], [@SHARES[0..1]], 'safe unseal is handed the second set');
	like($got->{terminal}, qr/still sealed.*can mean that at least one share was wrong/is,
		'and the holders are told what the sealed vault can mean');
	unlike($got->{terminal}, qr/so at least one of them was wrong/i,
		'since safe does not say whether the vault judged the shares');
};

# Shares that never reached a node say nothing about whether they were right.
subtest 'shares that no node judged are not called wrong' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 2);
	my $got = after_deploy(cluster => $nodes, answers => [@SHARES[0..1]], node_silent_after => 1);
	cmp_ok(scalar(@{$got->{prompts}}), '>=', 3, 'the holders are asked again, since the vault is still sealed');
	unlike($got->{terminal}, qr/so at least one of them was wrong/i, 'without being told that a share was wrong');
	like($got->{terminal}, qr/not ready for them/i, 'but that a node may not have been ready for them');
};

subtest 'the key holders are asked again only a bounded number of times' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 2);
	my $got = after_deploy(cluster => $nodes, answers => [(@WRONG) x 5]);
	is(scalar(@{$got->{prompts}}), 6, 'three sets of shares are asked for, and no more');
	ok(!(grep {!$_->{sealed}} values %$nodes), 'the vault stays sealed');
	is($got->{rc}, 0, 'and the vault is reported not ready, as after any deploy that leaves it sealed');
	my $seen = $got->{log}.$got->{terminal}.$got->{died};
	ok(!(grep {index($seen, $_) >= 0} @WRONG), 'showing no share');
};

# Once the shares are let go, nobody can open a node that is still sealed
# without gathering the key holders again, so the operator is told which.
subtest 'a node still sealed when the shares are let go is named' => sub {
	local $ENV{GENESIS_VAULT_LEADER_WAIT} = 30;
	my $nodes = cluster(nodes => [@NODES], threshold => 2);
	my $got = after_deploy(cluster => $nodes, answers => [@SHARES[0..1]],
		silent_nodes => {$NODES[2] => 1_000_000});
	is($got->{rc}, 1, 'the vault is ready for the exodus write, with a quorum open');
	ok($nodes->{$NODES[2]}{sealed}, 'though the node that never answered is still sealed');
	like($got->{terminal}, qr/\Q$NODES[2]\E.{0,40}still sealed/is, 'and the warning names it');
	like($got->{terminal}, qr/key holders.*by hand/is, 'saying that the key holders must open it themselves');
	unlike($got->{terminal}, qr/\Q$NODES[0]\E[^\n]*still sealed/i, 'and naming no node that opened');
	ok(!@{$got->{keys_after} // []}, 'the shares are let go all the same');
};

subtest 'no warning when every node opens' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 2);
	my $got = after_deploy(cluster => $nodes, answers => [@SHARES[0..1]]);
	unlike($got->{terminal}, qr/by hand/i, 'nothing is said about opening a node by hand');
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

# BOSH can finish while a restarted node is still starting, and a node that
# does not answer yet says nothing about whether it is sealed.
subtest 'nodes that do not answer at first are asked again, and then the holders are asked' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 2);
	my $got = after_deploy(cluster => $nodes, answers => [@SHARES[0..1]], silent_for => 2);
	is($got->{died}, '', 'nothing bails');
	is(scalar(@{$got->{prompts}}), 2, 'the threshold of shares is asked for once the nodes answer');
	ok(!(grep {$_->{sealed}} values %$nodes), 'and every node is unsealed');
	is($got->{rc}, 1, 'the vault is ready for the exodus write');
};

subtest 'a single-node vault that does not answer at first is asked again' => sub {
	my $nodes = cluster(nodes => [$NODES[0]], threshold => 3);
	my $got = after_deploy(cluster => $nodes, nodes => [], answers => [@SHARES[0..2]], silent_for => 2);
	is(scalar(@{$got->{prompts}}), 3, 'the threshold of shares is asked for once the vault answers');
	is($got->{rc}, 1, 'and the vault is ready');
};

# The nodes' own addresses may be unreachable from where Genesis runs,
# while the target still answers.
subtest 'when no node answers, the target is asked, and its threshold is used' => sub {
	local $ENV{GENESIS_VAULT_LEADER_WAIT} = 6;
	my $nodes = cluster(nodes => [@NODES], threshold => 2);
	my $got = after_deploy(cluster => $nodes, answers => [@SHARES[0..1]], node_silent_for => 1_000_000);
	cmp_ok(scalar(@{$got->{prompts}}), '>=', 2, 'the key holders are asked');
	like($got->{prompts}[0][0], qr/1 of 2/, 'for the threshold the target reported');
	unlike($got->{died} // '', qr/did not answer/i, 'and the deploy does not say the vault never answered');
};

subtest 'a vault that never answers ends the deploy with a clear message' => sub {
	local $ENV{GENESIS_VAULT_LEADER_WAIT} = 30;
	my $nodes = cluster(nodes => [@NODES], threshold => 3);
	my $got = after_deploy(cluster => $nodes, silent_for => 1_000_000);
	is(scalar(@{$got->{prompts}}), 0, 'nobody is asked');
	like($got->{died}, qr/did not answer within 30s/i, 'the deploy stops, saying the vault never answered');
	like($got->{died}, qr/key holders/i, 'that the key holders could not be asked');
	like($got->{died}, qr/re-run this deploy/i, 'and what to do next');
	cmp_ok($got->{waited}, '>=', 30, 'after waiting for the vault');
	cmp_ok($got->{waited}, '<=', 33, 'for no longer than the bound');
};

# A node that never answers holds a request for as long as it is allowed,
# and the target's engine client holds one for sixty seconds unless told
# otherwise.  Each request is capped at the time left, so the whole wait,
# the target included, stays within the bound.
subtest 'a wait on nodes that hold every request stays within the bound' => sub {
	local $ENV{GENESIS_VAULT_LEADER_WAIT} = 45;
	my $nodes = cluster(nodes => [@NODES], threshold => 3);
	my $got = after_deploy(cluster => $nodes, silent_for => 1_000_000, slow_silence => 1);
	like($got->{died}, qr/did not answer within 45s/i, 'the deploy stops, saying the vault never answered');
	cmp_ok($got->{waited}, '>=', 44, 'after waiting for the vault');
	cmp_ok($got->{waited}, '<=', 45.1, 'for no longer than the bound');
	ok(scalar(@{$got->{caps}{target} // []}), 'the target was asked as well');
	my @over = grep {$_->[0] > $_->[1] + 0.1} map {@$_} values %{$got->{caps}};
	is(scalar(@over), 0, 'and no request was allowed more than the time left');
};

subtest 'a single-node vault that holds every request is waited on within the bound' => sub {
	local $ENV{GENESIS_VAULT_LEADER_WAIT} = 30;
	my $nodes = cluster(nodes => [$NODES[0]], threshold => 3);
	my $got = after_deploy(cluster => $nodes, nodes => [], silent_for => 1_000_000, slow_silence => 1);
	like($got->{died}, qr/did not answer within 30s/i, 'the deploy stops, saying the vault never answered');
	cmp_ok($got->{waited}, '<=', 30.1, 'after no longer than the bound');
};

# --yes means that the run asks nothing, terminal or not.
subtest 'nothing is asked under --yes, even at a terminal' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 3);
	my $got = after_deploy(cluster => $nodes, answers => [@SHARES[0..2]], noprompt => 1);
	is(scalar(@{$got->{prompts}}), 0, 'nobody is asked');
	ok(!(grep {!$_->{sealed}} values %$nodes), 'the vault stays sealed');
	like($got->{died}, qr/re-run this deploy/i, 'and the sealed vault ends the deploy as before');
};

subtest 'nothing is asked without a terminal' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 3);
	my $got = after_deploy(cluster => $nodes, terminal => 0);
	is(scalar(@{$got->{prompts}}), 0, 'nobody is asked');
	like($got->{died}, qr/re-run this deploy/i, 'and the sealed vault ends the deploy as before');
};

# ===========================================================================
# _pre_deploy, with no stored keys
#
# A deploy that may restart its own secrets vault reads the vault's unseal
# keys first.  When none are stored, a run with a terminal goes ahead and
# says before BOSH runs that the key holders will be asked after it.  A run
# with no terminal, such as a CI job, stops before BOSH, because nobody
# could type a share after it, and it says so.
# ===========================================================================

subtest 'no stored keys and a terminal: the deploy goes ahead and the holders unseal every node' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 3, open => [@NODES]);
	my $got = after_deploy(cluster => $nodes, pre_deploy => 1, answers => [@SHARES[2..4]]);
	is($got->{pre_died}, '', '_pre_deploy does not bail');
	ok($got->{bosh_ran}, 'so BOSH runs');
	ok($got->{pre_state}{unseal_keys_from_holders}, 'with the deploy marked for its key holders');
	is_deeply($got->{pre_state}{secrets_vault_nodes}, [@NODES], 'and the nodes recorded while the vault still answered');
	like($got->{terminal}, qr/no unseal keys are stored.*key holders.*after/is,
		'the operator is told before BOSH runs that the holders will be asked afterwards');
	is(scalar(@{$got->{prompts}}), 3, 'after BOSH, exactly the threshold of shares is asked for');
	ok(!(grep {$_->{sealed}} values %$nodes), 'every node is unsealed');
	is($got->{rc}, 1, 'and the vault is ready for the exodus write');
	ok(!@{$got->{keys_after} // []}, 'holding no share afterwards');
	ok(!mentions_a_share($got->{log}.$got->{terminal}), 'and no share reaches the trace or the terminal');
};

subtest 'no stored keys and no terminal: the deploy stops before BOSH' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 3, open => [@NODES]);
	my $got = after_deploy(cluster => $nodes, pre_deploy => 1, terminal => 0);
	like($got->{pre_died}, qr/Cannot proceed with deployment/, '_pre_deploy bails');
	like($got->{pre_died}, qr/key holders/i, 'naming the key holders');
	like($got->{pre_died}, qr/terminal/i, 'and the terminal they need to type their shares into');
	like($got->{pre_died}, qr/piped through tee/i, 'it says that a deploy piped through tee has no terminal');
	unlike($got->{pre_died}, qr/store the unseal keys|vault\/seal\/keys/i,
		'and does not send the operator back to storing the keys in the vault');
	ok(!$got->{bosh_ran}, 'so BOSH never runs');
	is(scalar(@{$got->{prompts}}), 0, 'and nobody is asked');
};

subtest 'no stored keys under --yes at a terminal: the deploy stops before BOSH' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 3, open => [@NODES]);
	my $got = after_deploy(cluster => $nodes, pre_deploy => 1, noprompt => 1, answers => [@SHARES[0..2]]);
	like($got->{pre_died}, qr/Cannot proceed with deployment/, '_pre_deploy bails');
	like($got->{pre_died}, qr/key holders/i, 'naming the key holders');
	like($got->{pre_died}, qr/--yes/, 'and saying that --yes asks nothing');
	like($got->{pre_died}, qr/without --yes/, 'so the deploy should be run without it');
	unlike($got->{pre_died}, qr/store the unseal keys|vault\/seal\/keys/i,
		'and does not send the operator back to storing the keys in the vault');
	ok(!$got->{pre_state}{unseal_keys_from_holders}, 'nothing is marked for the key holders');
	ok(!$got->{bosh_ran}, 'BOSH never runs');
	is(scalar(@{$got->{prompts}}), 0, 'and nobody is asked');
};

subtest 'a dry run with --yes and no stored keys warns and goes ahead' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 3, open => [@NODES]);
	my $got = after_deploy(cluster => $nodes, pre_deploy => 1, dry_run => 1, noprompt => 1);
	is($got->{pre_died}, '', '_pre_deploy does not bail');
	ok(!$got->{pre_state}{unseal_keys_from_holders}, 'and marks nothing for the key holders');
	like($got->{terminal}, qr/dry run.*real deploy.*key holders/is, 'the operator is warned about a real deploy');
	is(scalar(@{$got->{prompts}}), 0, 'and nobody is asked');
};

# A dry run never restarts the vault, so nobody needs to type a share
# after it.  ocfp-cli and other jobs run it with no terminal.
subtest 'a dry run with no stored keys and no terminal goes ahead' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 3, open => [@NODES]);
	my $got = after_deploy(cluster => $nodes, pre_deploy => 1, dry_run => 1, terminal => 0);
	is($got->{pre_died}, '', '_pre_deploy does not bail');
	ok(!$got->{pre_state}{unseal_keys_from_holders}, 'and does not mark the dry run for the key holders');
	like($got->{terminal}, qr/dry run.*real deploy.*key holders/is,
		'the operator is warned that a real deploy will need the key holders');
	is(scalar(@{$got->{prompts}}), 0, 'and nobody is asked');
};

subtest 'a dry run with no stored keys and a terminal warns about the real deploy' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 3, open => [@NODES]);
	my $got = after_deploy(cluster => $nodes, pre_deploy => 1, dry_run => 1);
	is($got->{pre_died}, '', '_pre_deploy does not bail');
	ok(!$got->{pre_state}{unseal_keys_from_holders}, 'and does not mark the dry run for the key holders');
	like($got->{terminal}, qr/dry run.*real deploy.*key holders/is,
		'the warning is about a real deploy, not this one');
	unlike($got->{terminal}, qr/will be asked/i, 'and does not say that anyone will be asked now');
};

subtest 'too few stored keys still stops the deploy, terminal or not' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 3, open => [@NODES]);
	my $got = after_deploy(cluster => $nodes, pre_deploy => 1, stored => {key1 => $SHARES[0], key2 => $SHARES[1]});
	like($got->{pre_died}, qr/Cannot proceed with deployment/, '_pre_deploy bails as it did');
	like($got->{pre_died}, qr/only 2 unseal keys are stored.*the vault needs 3/s, 'naming how many keys are stored and needed');
	ok(!$got->{bosh_ran}, 'before BOSH runs');
	ok(!mentions_a_share($got->{pre_died}.$got->{log}.$got->{terminal}), 'showing neither stored key');
};

for my $count (3, 4) {
	subtest "$count stored keys stop the deploy of a vault whose threshold is five" => sub {
		my $nodes = cluster(nodes => [@NODES], threshold => 5, open => [@NODES]);
		my $got = after_deploy(cluster => $nodes, pre_deploy => 1,
			stored => {map {("key".($_ + 1) => $SHARES[$_])} 0 .. $count - 1});
		like($got->{pre_died}, qr/Cannot proceed with deployment/, '_pre_deploy bails');
		like($got->{pre_died}, qr/only $count unseal keys are stored.*the vault needs 5/s, 'naming both numbers');
		ok(!$got->{bosh_ran}, 'before BOSH runs');
		is(scalar(@{$got->{prompts}}), 0, 'and nobody is asked');
		ok(!mentions_a_share($got->{pre_died}.$got->{log}.$got->{terminal}), 'showing no stored key');
	};
}

subtest 'two stored keys are enough for a vault whose threshold is two' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 2, open => [@NODES]);
	my $got = after_deploy(cluster => $nodes, pre_deploy => 1, stored => {key1 => $SHARES[0], key2 => $SHARES[1]});
	is($got->{pre_died}, '', '_pre_deploy does not bail');
	ok($got->{bosh_ran}, 'so BOSH runs');
	is(scalar(@{$got->{prompts}}), 0, 'nobody is asked after BOSH');
	ok(!(grep {$_->{sealed}} values %$nodes), 'and the two stored keys unseal every node');
	is($got->{rc}, 1, 'the vault is ready for the exodus write');
};

subtest 'stored keys: nothing changes' => sub {
	my $nodes = cluster(nodes => [@NODES], threshold => 3, open => [@NODES]);
	my $got = after_deploy(cluster => $nodes, pre_deploy => 1,
		stored => {map {("key".($_ + 1) => $SHARES[$_])} 0..4});
	is($got->{pre_died}, '', '_pre_deploy does not bail');
	ok(!$got->{pre_state}{unseal_keys_from_holders}, 'and does not mark the deploy for its key holders');
	is(scalar(@{$got->{prompts}}), 0, 'nobody is asked after BOSH');
	ok(!(grep {$_->{sealed}} values %$nodes), 'and the stored keys unseal every node');
};

done_testing;
