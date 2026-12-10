#!/usr/bin/env perl
use strict;
use warnings;

# `bosh create-env` rewrites the state file while it works, so an attempt that
# died partway still recorded what it had already changed on the IaaS.  These
# tests cover the selection that makes the next deploy, and the next
# terminate, build on that state instead of on the state the last successful
# deploy left behind.

use lib 'lib';
use lib 't';
use helper;
use Test::More;
use Test::Exception;
use File::Temp qw/tempdir/;
use Time::Piece;

use Genesis;
use_ok 'Genesis::Config';
provide_rc();
use_ok 'Genesis::Env';
use_ok 'Genesis::Env::Deployment';
use_ok 'Genesis::Env::DeploymentManager';

my $workdir = tempdir(CLEANUP => 1);
my $seq = 0;

# A deployment record in the shape Genesis writes one: artifacts as a hash of
# local file paths, keyed by type.
sub make_record {
	my (%opts) = @_;
	my $name = $opts{name} // 'test-env';
	my $dir = "$workdir/record-" . ++$seq;
	mkdir_or_fail($dir);

	my %artifacts;
	for my $type (keys %{$opts{artifacts} // {}}) {
		my $file = "$dir/$name-$type." . ($type eq 'state' ? 'json' : 'yml');
		$file = "$dir/$name.yml" if $type eq 'manifest';
		mkfile_or_fail($file, $opts{artifacts}{$type});
		$artifacts{$type} = $file;
	}

	return bless {
		env => Mock->new(name => $name),
		timestamp => $opts{timestamp},
		data => {
			action => $opts{action} // 'deploy',
			result => $opts{result} // 'success',
			reason => 'testing',
			genesis_version => '3.2.0',
			user => {shell => '/bin/bash'},
			kit => {id => 'test/1.0', name => 'test', version => '1.0', is_dev => 0, features => []},
			manifest => {type => 'bosh', sha2 => 'abc123'},
			%{$opts{data} // {}},
		},
		artifacts => (keys %artifacts)
			? {format => 'local-file-hash', data => \%artifacts}
			: undef,
	}, 'Genesis::Env::Deployment';
}

sub make_manager {
	my (@records) = @_;
	# Newest first, the order _all() guarantees.
	return bless {
		env => Mock->new(name => 'test-env'),
		__all_deployments => [@records],
	}, 'Genesis::Env::DeploymentManager';
}

# ===========================================================================
subtest 'has_artifact answers without fetching anything' => sub {
	plan tests => 7;

	my $record = make_record(
		timestamp => '20260101120000',
		artifacts => {state => '{"vm":"i-123"}', manifest => "---\nname: test-env\n"},
	);
	ok($record->has_artifact('state'), 'finds an artifact by type');
	ok($record->has_artifact('manifest'), 'finds the manifest too');
	ok($record->has_artifact('test-env-state.json'), 'finds an artifact by filename');
	ok(!$record->has_artifact('store'), 'says no to an artifact it does not carry');

	my $bare = make_record(timestamp => '20260101110000');
	ok(!$bare->has_artifact('state'), 'a record with no artifacts carries nothing');
	is_deeply([$bare->artifact_types], [], 'artifact_types is empty rather than fatal');
	is_deeply([$bare->artifact_filenames], [], 'artifact_filenames is empty rather than fatal');
};

# ===========================================================================
subtest 'latest(artifacts => ...) prefers the newest attempt that archived them' => sub {
	plan tests => 9;

	my $failed = make_record(
		timestamp => '20260101130000', result => 'failed',
		artifacts => {state => '{"vm":"new"}', manifest => "---\nname: new\n"},
	);
	my $succeeded = make_record(
		timestamp => '20260101120000',
		artifacts => {state => '{"vm":"old"}', manifest => "---\nname: old\n"},
	);
	my $mgr = make_manager($failed, $succeeded);

	is($mgr->latest(action => 'deploy', artifacts => ['state']), $failed,
		'the failed attempt wins, because its state file is the newer one');
	is($mgr->latest, $succeeded,
		'latest() with no artifacts still skips the failure, so the manifest diff stays honest');
	is($mgr->latest(action => 'deploy', artifacts => ['state', 'manifest']),
		$failed, 'the manifest that pairs with that state comes from the same record');

	# A failure that never got as far as archiving a state file must not
	# displace the deploy that did.
	my $stateless = make_record(
		timestamp => '20260101140000', result => 'failed',
		artifacts => {manifest => "---\nname: nostate\n"},
	);
	is(make_manager($stateless, $succeeded)->latest(action => 'deploy', artifacts => ['state']),
		$succeeded, 'a failure with no state file is passed over');

	my $terminated = make_record(
		timestamp => '20260101150000', action => 'terminate', result => 'failed',
		artifacts => {state => '{"vm":"gone"}'},
	);
	is(make_manager($terminated, $succeeded)->latest(action => 'deploy', artifacts => ['state']),
		$succeeded, 'the action filter keeps terminations out of the deploy search');
	is(make_manager($terminated, $succeeded)->latest(action => 'terminate', artifacts => ['state']),
		$terminated, 'and finds them when they are what was asked for');

	is(make_manager()->latest(action => 'deploy', artifacts => ['state']), undef,
		'no records at all means nothing to recover');

	# Asking for artifacts is what admits failed records; a caller that wants
	# a failed record without naming an artifact still has to say so.
	is($mgr->latest(action => 'deploy', include_failed => 1), $failed,
		'include_failed alone still admits the failure, as before');

	throws_ok {$mgr->latest(artifacts => [])} qr/At least one artifact/,
		'an empty artifact list is a bug, not a match-everything';
};

# ===========================================================================
subtest '_recovered_create_env_state extracts the state of a failed attempt' => sub {
	plan tests => 9;

	my $failed = make_record(
		timestamp => '20260101130000', result => 'failed',
		artifacts => {
			state => '{"current_vm_cid":"vm-new"}',
			store => "---\nstore: new\n",
			manifest => "---\nname: new\n",
		},
	);
	my $succeeded = make_record(
		timestamp => '20260101120000',
		artifacts => {state => '{"current_vm_cid":"vm-old"}', manifest => "---\nname: old\n"},
	);

	my $mgr = make_manager($failed, $succeeded);
	my $env = bless {name => 'test-env', __tmp => "$workdir/env-work"}, 'Genesis::Env';
	mkdir_or_fail($env->{__tmp});

	no warnings qw/redefine once/;
	local *Genesis::Env::deployments = sub {$mgr};
	local *Genesis::Env::manifest_store = sub {'hybrid'};

	my $recovered = $env->_recovered_create_env_state();
	ok($recovered->{state}, 'a state file came back');
	is(slurp($recovered->{state}), '{"current_vm_cid":"vm-new"}',
		'it is the state the failed attempt wrote, not the older one');
	is(slurp($recovered->{store}), "---\nstore: new\n",
		'the credentials store travels with it');
	is($recovered->{timestamp}, '20260101130000', 'the record it came from is named');

	# Nothing to recover once a deploy has succeeded on top of the failure.
	my $clean = make_manager($succeeded, $failed);
	local *Genesis::Env::deployments = sub {$clean};
	is_deeply($env->_recovered_create_env_state(), {},
		'a successful newest deploy leaves nothing to recover');

	# Repository-mode environments keep their state on disk, refreshed by the
	# failed deploy itself, so there is nothing to pull out of the archive.
	local *Genesis::Env::deployments = sub {$mgr};
	local *Genesis::Env::manifest_store = sub {'repository'};
	is_deeply($env->_recovered_create_env_state(), {},
		'repository mode reads its state from the repository');

	# A failed attempt that archived a state file but no store.
	my $no_store = make_record(
		timestamp => '20260101140000', result => 'failed',
		artifacts => {state => '{"current_vm_cid":"vm-solo"}'},
	);
	local *Genesis::Env::deployments = sub {make_manager($no_store, $succeeded)};
	local *Genesis::Env::manifest_store = sub {'hybrid'};
	my $solo = $env->_recovered_create_env_state();
	is(slurp($solo->{state}), '{"current_vm_cid":"vm-solo"}', 'the state still comes back');
	is($solo->{store}, undef, 'and no store is invented for it');
	is($solo->{timestamp}, '20260101140000', 'from the attempt that wrote it');
};

# ===========================================================================
# A successful terminate destroyed the VM and disk every earlier state file
# names, so nothing from before it may feed the next create-env.
subtest '_recovered_create_env_state stops at a successful terminate' => sub {
	plan tests => 4;

	my $deployed = make_record(
		timestamp => '20260201120000',
		artifacts => {state => '{"current_vm_cid":"vm-deployed"}', manifest => "---\nname: deployed\n"},
	);
	my $failed = make_record(
		timestamp => '20260201130000', result => 'failed',
		artifacts => {state => '{"current_vm_cid":"vm-failed"}', manifest => "---\nname: failed\n"},
	);
	my $terminated = make_record(
		timestamp => '20260201140000', action => 'terminate',
	);

	my $env = bless {name => 'test-env', __tmp => "$workdir/env-terminated"}, 'Genesis::Env';
	mkdir_or_fail($env->{__tmp});

	no warnings qw/redefine once/;
	local *Genesis::Env::manifest_store = sub {'hybrid'};
	local *Genesis::Env::deployments = sub {make_manager($terminated, $failed, $deployed)};
	is_deeply($env->_recovered_create_env_state(), {},
		'no state is recovered across a successful terminate');

	my $retry = make_record(
		timestamp => '20260201150000', result => 'failed',
		artifacts => {state => '{"current_vm_cid":"vm-retry"}', manifest => "---\nname: retry\n"},
	);
	local *Genesis::Env::deployments = sub {make_manager($retry, $terminated, $failed, $deployed)};
	my $recovered = $env->_recovered_create_env_state();
	is(slurp($recovered->{state}), '{"current_vm_cid":"vm-retry"}',
		'a failed redeploy after terminate is recovered on the next retry');
	is($recovered->{timestamp}, '20260201150000', 'from the retry that wrote it');

	# A failed terminate leaves the env partly deployed, so it is no boundary.
	my $term_failed = make_record(
		timestamp => '20260201140000', action => 'terminate', result => 'failed',
	);
	local *Genesis::Env::deployments = sub {make_manager($term_failed, $failed, $deployed)};
	is(slurp($env->_recovered_create_env_state()->{state}), '{"current_vm_cid":"vm-failed"}',
		'a failed terminate does not hide the failed deploy before it');
};

# ===========================================================================
subtest '_terminate_state_source picks what delete-env is handed' => sub {
	plan tests => 5;

	my $deployed = make_record(
		timestamp => '20260301120000',
		artifacts => {state => '{"current_vm_cid":"vm-deployed"}', manifest => "---\nname: deployed\n"},
	);
	my $env = bless {name => 'test-env'}, 'Genesis::Env';

	no warnings qw/redefine once/;
	local *Genesis::Env::deployments = sub {make_manager($deployed)};
	is($env->_terminate_state_source, $deployed, 'the last deploy, when nothing came after it');

	my $term_failed = make_record(
		timestamp => '20260301130000', action => 'terminate', result => 'failed',
		artifacts => {state => '{"disks":["disk-1"]}', manifest => "---\nname: deployed\n"},
	);
	local *Genesis::Env::deployments = sub {make_manager($term_failed, $deployed)};
	is($env->_terminate_state_source, $term_failed,
		"the terminate source uses a failed terminate's partial state");

	my $terminated = make_record(
		timestamp => '20260301140000', action => 'terminate',
	);
	local *Genesis::Env::deployments = sub {make_manager($terminated, $term_failed, $deployed)};
	is($env->_terminate_state_source, undef,
		'the terminate source never reaches past a successful terminate');

	# A record with a manifest and no state is the fallback, as a successful
	# deploy that archived no state file always was.
	my $stateless = make_record(
		timestamp => '20260301150000',
		artifacts => {manifest => "---\nname: stateless\n"},
	);
	local *Genesis::Env::deployments = sub {make_manager($stateless, $terminated, $deployed)};
	is($env->_terminate_state_source, $stateless, 'a manifest-only record since the terminate is the fallback');

	local *Genesis::Env::deployments = sub {make_manager()};
	is($env->_terminate_state_source, undef, 'no history means no source');
};

# ===========================================================================
# A terminate whose delete step exited 0 removed the deployment even when a
# later step failed and the record says so, so it ends the history that
# state lookups may read, and the environment reads as terminated.
subtest 'a failed terminate whose delete went through is a boundary' => sub {
	plan tests => 9;

	my $deployed = make_record(
		timestamp => '20260501120000',
		artifacts => {state => '{"current_vm_cid":"vm-gone"}', manifest => "---\nname: d\n"},
	);
	my $deleted = make_record(
		timestamp => '20260501130000', action => 'terminate', result => 'failed',
		data => {delete_rc => 0},
		artifacts => {manifest => "---\nname: d\n", vars => "x: 1\n"},
	);
	my $not_deleted = make_record(
		timestamp => '20260501130000', action => 'terminate', result => 'failed',
		data => {delete_rc => 1},
		artifacts => {state => '{"disks":["disk-left"]}', manifest => "---\nname: d\n"},
	);

	ok($deleted->deleted_deployment, 'a terminate whose delete exited 0 deleted the deployment');
	ok(!$not_deleted->deleted_deployment, 'one whose delete failed did not');
	ok(!$deployed->deleted_deployment, 'and a deploy never does');

	my $env = bless {name => 'test-env', __tmp => "$workdir/env-boundary"}, 'Genesis::Env';
	mkdir_or_fail($env->{__tmp});
	no warnings qw/redefine once/;
	local *Genesis::Env::manifest_store = sub {'hybrid'};
	local *Genesis::Env::deployments = sub {make_manager($deleted, $deployed)};

	is($env->_terminate_state_source, undef,
		'the next terminate is handed no state from before the delete');
	is_deeply($env->_recovered_create_env_state, {},
		'and the next deploy recovers none');

	my $mgr = make_manager($deleted, $deployed);
	is($mgr->latest->timestamp, '20260501130000',
		'latest() is the terminate, so last_deployed_manifest finds nothing deployed');
	is($mgr->current_state, 'terminated', 'the environment reads as terminated');

	is(make_manager($not_deleted, $deployed)->current_state, 'deployed',
		'a failed delete leaves it reading as deployed');
	is(make_manager($not_deleted, $deployed)->latest->timestamp, '20260501120000',
		'and latest() passes over it to the deploy');
};

# ===========================================================================
# A delete-env that failed partway rewrote the state file, so the next
# deploy builds on that state rather than on the one from before it.
subtest "_recovered_create_env_state recovers a failed terminate's state" => sub {
	plan tests => 3;

	my $deployed = make_record(
		timestamp => '20260601120000',
		artifacts => {state => '{"current_vm_cid":"vm-deployed"}', manifest => "---\nname: d\n"},
	);
	my $partial = make_record(
		timestamp => '20260601130000', action => 'terminate', result => 'failed',
		data => {delete_rc => 1},
		artifacts => {state => '{"disks":["disk-left"]}', store => "store: s\n", manifest => "---\nname: d\n"},
	);

	my $env = bless {name => 'test-env', __tmp => "$workdir/env-partial"}, 'Genesis::Env';
	mkdir_or_fail($env->{__tmp});
	no warnings qw/redefine once/;
	local *Genesis::Env::manifest_store = sub {'hybrid'};
	local *Genesis::Env::deployments = sub {make_manager($partial, $deployed)};

	my $recovered = $env->_recovered_create_env_state;
	is(slurp($recovered->{state}), '{"disks":["disk-left"]}',
		'the state the failed delete-env left is recovered');
	is(slurp($recovered->{store}), "store: s\n", 'with its store');
	is($recovered->{timestamp}, '20260601130000', 'from the terminate that wrote it');
};

# ===========================================================================
subtest 'last_deployed_manifest after a successful terminate' => sub {
	plan tests => 3;

	require IO::Compress::Gzip;
	require MIME::Base64;
	my $gz;
	IO::Compress::Gzip::gzip(\"---\nname: test-env\n" => \$gz);
	my %exodus = (
		manifest      => MIME::Base64::encode_base64($gz, ''),
		manifest_type => 'entombed',
		manifest_sha1 => 'abc',
		dated         => '2026-04-01 12:00:00',
	);

	my $repo = "$workdir/repo-terminated";
	mkdir_or_fail($_) for $repo, "$repo/.genesis", "$repo/.genesis/manifests";
	mkfile_or_fail("$repo/.genesis/manifests/test-env-state.json", '{"current_vm_cid":"vm-gone"}');
	mkfile_or_fail("$repo/.genesis/manifests/test-env.yml", "---\nname: test-env\n");

	my $deployed = make_record(
		timestamp => '20260401120000',
		artifacts => {state => '{"current_vm_cid":"vm-gone"}', manifest => "---\nname: test-env\n"},
	);
	my $terminated = make_record(timestamp => '20260401130000', action => 'terminate');

	my $env = bless {name => 'test-env', __tmp => "$workdir/env-ldm"}, 'Genesis::Env';
	mkdir_or_fail($env->{__tmp});

	no warnings qw/redefine once/;
	local *Genesis::Env::notify         = sub {};
	local *Genesis::Env::manifest_store = sub {'hybrid'};
	local *Genesis::Env::use_create_env = sub {1};
	local *Genesis::Env::path           = sub {"$repo/$_[1]"};
	local *Genesis::Env::exodus_lookup  = sub {$exodus{$_[1]}};
	local *Genesis::Env::deployments    = sub {make_manager($terminated, $deployed)};

	my $results = $env->last_deployed_manifest(files => 1, contents => 0);
	ok($results->{not_found}, 'last_deployed_manifest is not found after a terminate');
	ok(!exists $results->{manifest}, 'even with an exodus manifest key and a local manifest present');
	ok(!exists $results->{state}, 'and the local state file is not adopted');
};

# ===========================================================================
subtest '_copy_cached_files_to_repository keeps the repository state current' => sub {
	plan tests => 4;

	my $repo = "$workdir/repo";
	mkdir_or_fail($repo);
	mkdir_or_fail("$repo/.genesis");
	mkdir_or_fail("$repo/.genesis/manifests");

	my $cache = "$workdir/cache";
	mkdir_or_fail($cache);
	mkfile_or_fail("$cache/test-env-state.json", '{"current_vm_cid":"vm-new"}');

	my $env = bless {name => 'test-env'}, 'Genesis::Env';

	no warnings qw/redefine once/;
	local *Genesis::Env::path = sub {"$repo/$_[1]"};
	local *Genesis::Env::deployment_cache_path_lookup = sub {
		my ($self, $descriptor) = @_;
		return "$cache/test-env-state.json" if $descriptor eq 'state';
		return "$cache/test-env-store.yml";  # never written, so never copied
	};

	ok($env->_copy_cached_files_to_repository('state', 'store'), 'the copy reports success');
	ok(-f "$repo/.genesis/manifests/test-env-state.json", 'the state file landed in the repository');
	is(slurp("$repo/.genesis/manifests/test-env-state.json"), '{"current_vm_cid":"vm-new"}',
		'with the contents the failed attempt wrote');
	ok(!-f "$repo/.genesis/manifests/test-env-store.yml",
		'a descriptor with no file on disk is skipped');
};

done_testing;
