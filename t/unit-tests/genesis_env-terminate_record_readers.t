#!/usr/bin/env perl
# A terminate writes a record, and its git block is whatever HEAD the
# operator stood on.  The readers that drive pipeline certification, pending
# changes, the deploy reason, and the deployed target are held to deploy
# records, so a terminate changes nothing they report.  Info shows the
# terminate itself, and says so when the record archived no files.  Info and
# deploy warn of a terminate an older Genesis never recorded, and go on.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;

use Test::More;
use Test::Output;
use Time::Piece;

use Genesis;
use Genesis::Commands;
use Genesis::Commands::Env;
use Genesis::Commands::Info;
use Genesis::CI::Walk;
use Genesis::Env;
use Genesis::Env::Deployment;
use Genesis::Env::DeploymentManager;
use Genesis::Env::PendingChanges;

sub record {
	my (%opts) = @_;
	return bless {
		env       => Mock->new(name => 'test-env'),
		timestamp => $opts{timestamp},
		data      => {
			action          => $opts{action},
			result          => $opts{result} // 'success',
			reason          => 'testing',
			genesis_version => '3.2.0',
			user            => {shell => 'operator'},
			started         => Time::Piece->strptime($opts{timestamp}, '%Y%m%d%H%M%S'),
			completed       => Time::Piece->strptime($opts{timestamp}, '%Y%m%d%H%M%S'),
			($opts{action} eq 'deploy' ? (
				kit      => {id => 'test/1.0', name => 'test', version => '1.0', is_dev => 0, features => ''},
				manifest => {type => 'bosh', sha2 => 'abc123'},
			) : ()),
			git => {branch => 'test-env', commit => $opts{commit}, control_commit => $opts{control}},
		},
		artifacts => undef,
	}, 'Genesis::Env::Deployment';
}

# Newest first: a terminate taken from an unrelated HEAD, over the deploy.
my $deployed = record(timestamp => '20260501120000', action => 'deploy',
	commit => 'd1d1d1d1', control => 'c1c1c1c1');
my $terminated = record(timestamp => '20260501130000', action => 'terminate',
	commit => 'h9h9h9h9', control => 'c9c9c9c9');
my $mgr = bless {env => undef, __all_deployments => [$terminated, $deployed]},
	'Genesis::Env::DeploymentManager';

my $env = Mock->new(
	name        => 'test-env',
	with_vault  => sub { $_[0] },
	deployments => sub { $mgr },
	propagation_files => sub { () },
);

subtest 'certified_for reads the last deploy, not a newer terminate' => sub {
	my $certified = Genesis::CI::Walk::certified_for($env);
	is($certified->{state}, 'certified', 'the environment is still certified');
	is($certified->{control_commit}, 'c1c1c1c1', 'by the control commit its last deploy recorded');
	is($certified->{commit}, 'd1d1d1d1', 'naming the commit that deploy ran');
};

subtest 'deployed_record reads the last deploy, not a newer terminate' => sub {
	my $record = Genesis::Env::deployed_record($env);
	is($record->{git}{commit}, 'd1d1d1d1', 'the deployed commit is the deploy\'s');
	is($record->{git}{control_commit}, 'c1c1c1c1', 'and so is the control commit');
};

subtest '_record of the pending changes reads the last deploy, not a newer terminate' => sub {
	my $pending = bless {env => $env}, 'Genesis::Env::PendingChanges';
	is($pending->_record, $deployed, 'the record compared against is the deploy');
};

subtest '_derive_deploy_reason reads the last deploy, not a newer terminate' => sub {
	my $git = Mock->new(
		sha => sub {
			my (undef, $ref, %o) = @_;
			return 'd1d1d1d1' if $ref eq 'HEAD';
			return $o{short} ? substr($ref, 0, 4) : $ref;
		},
		log_subjects => sub { () },
	);
	is(Genesis::Commands::Env::_derive_deploy_reason($env, $git), 'Redeploy of d1d1',
		'HEAD is still the commit last deployed');
};

# Runs info over the given history, newest first, with the given exodus data,
# in the given store, and with the given terminate kept, if any.
sub information_over {
	my ($records, $exodus, %o) = @_;
	my $fake_env = bless({}, 'FakeEnv');
	my $info_mgr = bless {env => $fake_env, __all_deployments => [@$records]},
		'Genesis::Env::DeploymentManager';

	no warnings qw/redefine once/;
	local *Genesis::Top::new = sub { bless({}, 'FakeTop') };
	local *FakeTop::load_env = sub { $fake_env };
	local *FakeEnv::with_vault = sub { $_[0] };
	local *FakeEnv::manifest_store = sub { $o{store} // 'hybrid' };
	local *FakeEnv::_pending_terminate = sub { $o{pending} };
	local *FakeEnv::_pending_terminate_dir = sub { '/checkout/.genesis/pending-terminate/test-env' };
	local *FakeEnv::kit = sub { bless({}, 'FakeKit') };
	local *FakeKit::has_hook = sub { 0 };
	local *FakeKit::version = sub { "1.0" };
	local *FakeKit::id = sub { "test/1.0" };
	local *FakeEnv::has_hook = sub { 0 };
	local *FakeEnv::download_required_configs = sub { $_[0] };
	local *FakeEnv::type = sub { 'bosh' };
	local *FakeEnv::name = sub { 'test-env' };
	local *FakeEnv::use_create_env = sub { 0 };
	local *FakeEnv::deployments = sub { $info_mgr };
	local *FakeEnv::exodus_lookup = sub { $exodus };
	local *FakeEnv::warn_terminated_without_record = \&Genesis::Env::warn_terminated_without_record;
	local $Genesis::Commands::COMMAND_OPTIONS = {};

	return combined_from { Genesis::Commands::Info::information('test-env') };
}

my $unrecorded = qr/newest successful record in its deployment history is still the deploy/;

# The output as one line, so a phrase reads the same wherever it wrapped.
sub flat { return $_[0] =~ s/\s+/ /gr }

subtest 'information shows an artifact-less terminate record' => sub {
	my $bare = record(timestamp => '20260601130000', action => 'terminate',
		commit => 'h9h9h9h9', control => 'c9c9c9c9');
	my $out = information_over([$bare, $deployed], {});
	like($out, qr/Terminated/, 'the record is shown as a termination');
	like($out, qr/Archived Files:\s*\n\s*no artifacts/, 'and its archive says it holds no artifacts');
	unlike(flat($out), $unrecorded, 'and a recorded terminate is not warned of');
};

subtest 'information warns of a terminate an older Genesis never recorded' => sub {
	my $out = information_over([$deployed], {});
	like($out, qr/\[WARNING\]/, 'a warning is shown');
	like(flat($out), $unrecorded, 'saying the history still ends in the deploy');
	like(flat($out), qr/exodus data of test-env is gone/, 'naming the environment');
	like(flat($out), qr/genesis test-env terminate/, 'and giving the remedy');
	like($out, qr/Deployed/, 'and the deploy is still shown');
};

subtest 'information gives no such warning for a deployed environment' => sub {
	my $out = information_over([$deployed], {kit_name => 'test', dated => '2026-05-01'});
	unlike(flat($out), $unrecorded, 'its exodus data is still there');
};

subtest 'information names a kept terminate rather than an earlier Genesis' => sub {
	my $out = information_over([$deployed], {},
		pending => {timestamp => '20260601130000', delete_rc => 0, result => 'success'});
	like(flat($out), $unrecorded, 'the history is still said to end in the deploy');
	like(flat($out), qr/termination at 20260601130000/, 'the kept termination is named by its time');
	like(flat($out), qr{kept in /checkout/\.genesis/pending-terminate/test-env}, 'and by where it is kept');
	unlike(flat($out), qr/earlier Genesis/, 'and an earlier Genesis is not blamed');
	like(flat($out), qr/genesis test-env terminate/, 'and the command that writes its record is given');
};

subtest 'information gives no such warning in a repository store' => sub {
	my $out = information_over([$deployed], {}, store => 'repository');
	unlike(flat($out), $unrecorded, 'a repository store writes no record a terminate could add');
};

# Runs Genesis::Env::deploy with each phase stood in for, over the given
# history and exodus data, and reports the output and what the deploy did.
sub deploy_over {
	my ($records, $exodus, %o) = @_;
	my $deploy_env = bless({}, 'Genesis::Env');
	my $mgr = bless {env => $deploy_env, __all_deployments => [@$records]},
		'Genesis::Env::DeploymentManager';
	my %ran;

	no warnings qw/redefine once/;
	local *Genesis::Env::name = sub { 'test-env' };
	local *Genesis::Env::deployment_change_reason_required_size_policy = sub { 0 };
	local *Genesis::Env::_pending_terminate = sub { undef };
	local *Genesis::Env::manifest_store = sub { $o{store} // 'hybrid' };
	local *Genesis::Env::deployment_cache_setup = sub { 1 };
	local *Genesis::Env::deployments = sub { $mgr };
	local *Genesis::Env::exodus_lookup = sub { $exodus };
	local *Genesis::Env::use_create_env = sub { 0 };
	local *Genesis::Env::_pre_deploy = sub { $ran{pre} = 1 };
	local *Genesis::Env::_deploy_to_bosh = sub { $ran{deploy} = 1 };
	local *Genesis::Env::_post_deploy = sub { $ran{post} = 1; 'deployed' };

	my $result;
	my $out = combined_from { $result = $deploy_env->deploy(reason => 'testing') };
	return ($out, \%ran, $result);
}

subtest 'deploy warns of a terminate an older Genesis never recorded, and goes on' => sub {
	my ($out, $ran, $result) = deploy_over([$deployed], {});
	like($out, qr/\[WARNING\]/, 'a warning is shown');
	like(flat($out), $unrecorded, 'saying the history still ends in the deploy');
	like(flat($out), qr/exodus data of test-env is gone/, 'naming the environment');
	like(flat($out), qr/genesis test-env terminate/, 'and giving the remedy');
	ok($ran->{deploy}, 'the deploy still goes ahead');
	is($result, 'deployed', 'and its outcome is returned');
};

subtest 'deploy gives no such warning where the signature is not there' => sub {
	my $terminate = record(timestamp => '20260601130000', action => 'terminate',
		commit => 'h9h9h9h9', control => 'c9c9c9c9');
	my $failed = record(timestamp => '20260601140000', action => 'deploy',
		result => 'failed', commit => 'd2d2d2d2', control => 'c2c2c2c2');
	for my $case (
		['an environment never deployed', [], {}],
		['an environment whose last successful record is a terminate', [$failed, $terminate, $deployed], {}],
		['a deployed environment with exodus data', [$deployed], {kit_name => 'test'}],
		['an environment in a repository store', [$deployed], {}, store => 'repository'],
	) {
		my ($label, $records, $exodus, %o) = @$case;
		my ($out, $ran) = deploy_over($records, $exodus, %o);
		unlike(flat($out), $unrecorded, "no warning for $label");
		ok($ran->{deploy}, "and $label still deploys");
	}
};

done_testing;
