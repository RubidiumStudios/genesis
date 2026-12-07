#!/usr/bin/env perl
# A terminate writes a record, and its git block is whatever HEAD the
# operator stood on.  The readers that drive pipeline certification, pending
# changes, the deploy reason, and the deployed target are held to deploy
# records, so a terminate changes nothing they report.  Info shows the
# terminate itself, and says so when the record archived no files.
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

subtest 'information shows an artifact-less terminate record' => sub {
	my $bare = record(timestamp => '20260601130000', action => 'terminate',
		commit => 'h9h9h9h9', control => 'c9c9c9c9');
	my $info_mgr = bless {env => undef, __all_deployments => [$bare, $deployed]},
		'Genesis::Env::DeploymentManager';

	no warnings qw/redefine once/;
	local *Genesis::Top::new = sub { bless({}, 'FakeTop') };
	local *FakeTop::load_env = sub { bless({}, 'FakeEnv') };
	local *FakeEnv::with_vault = sub { $_[0] };
	local *FakeEnv::manifest_store = sub { 'hybrid' };
	local *FakeEnv::kit = sub { bless({}, 'FakeKit') };
	local *FakeKit::has_hook = sub { 0 };
	local *FakeEnv::has_hook = sub { 0 };
	local *FakeEnv::download_required_configs = sub { $_[0] };
	local *FakeEnv::type = sub { 'bosh' };
	local *FakeEnv::name = sub { 'test-env' };
	local *FakeEnv::deployments = sub { $info_mgr };
	local $Genesis::Commands::COMMAND_OPTIONS = {};

	my $out = combined_from { Genesis::Commands::Info::information('test-env') };
	like($out, qr/Terminated/, 'the record is shown as a termination');
	like($out, qr/Archived Files:\s*\n\s*no artifacts/, 'and its archive says it holds no artifacts');
};

done_testing;
