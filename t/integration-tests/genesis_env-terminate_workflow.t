#!perl
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Test::More;
use Test::Deep;
use Test::Exception;
use Test::Output;
use Test::Exit;
use Cwd qw/cwd abs_path/;
use Time::Piece;
use File::Path qw/rmtree/;
use JSON::PP qw/decode_json/;

# Initialize Genesis
use_ok 'Genesis::Config';
# Initialize $Genesis::RC for tests that consult global config
provide_rc();

use_ok 'Genesis::Env';
use Service::BOSH;
use Genesis::Top;
use Genesis::Env;
use Genesis;

# BOSH mock setup
local $ENV{BOSH_NON_INTERACTIVE} = 1;
local $ENV{GENESIS_BOSH_COMMAND};

# A worker whose environment carries no USER leaves the deployment record
# with no identity in it, because Genesis::Env::DeploymentManager composes
# user.shell from `who` and $ENV{USER} with nothing behind them, and the rows
# below read that value back.  The default is named here, ahead of every
# deployment this file builds, so the record and the rows agree on it.
local $ENV{USER} = $ENV{USER} || 'unknown';
write_bosh_config 'standalone';
my ($director1) = fake_bosh_directors(
    {alias => 'standalone'},
);
fake_bosh;

# Disable the 'script' pseudo-tty wrapper that BOSH::execute uses for
# interactive commands.  Without a controlling terminal (e.g., under prove)
# macOS 'script' fails with "tcgetattr/ioctl: Operation not supported on
# socket" and the underlying bosh command never runs.  Force interactive => 0
# so fake_bosh output goes straight to stdout.
{
	no warnings 'redefine';
	my $orig_execute = \&Service::BOSH::execute;
	*Service::BOSH::execute = sub {
		my ($self, @cmd) = @_;
		if (ref($cmd[0]) eq 'HASH') {
			$cmd[0]->{interactive} = 0;
		}
		return $orig_execute->($self, @cmd);
	};
}

# Environment setup
$ENV{GENESIS_CALLBACK_BIN} ||= abs_path('bin/genesis');
$ENV{GENESIS_LIB} ||= abs_path('lib');
$ENV{NOCOLOR} = 1;
$ENV{GENESIS_OUTPUT_COLUMNS} = 999;

sub reset_exodus_data {
	my $env = shift;
	my $action = scalar(@_) % 2 ? shift : 'deploy';
	my %overrides = @_;

	note "-- resetting exodus data for ".$env->name;

	$action //= 'deploy';
	$env->vault->clear($env->exodus_base,1);

	# Write exodus data directly to vault (bypass update_deployment_exodus
	# which tries to extract manifest data for 'deploy' actions)
	$env->vault->query('set', $env->exodus_base,
		'deployer=test-user',
		'dated=2024-12-06 01:23:45 +0000',
		'completed=2024-12-06 11:23:58 +0000',
		'kit_name=dev',
		'kit_version=latest',
		'kit_is_dev=1',
	);

	# Write deployment audit entry directly to vault using 'state' field
	# which triggers the sanitize path in Deployment->new (fills defaults
	# for kit, user, manifest, etc.)
	#
	# Use a 2024 base timestamp (always older than the 2025 terminate dates
	# used in assertions) but increment the seconds to ensure uniqueness
	# across repeated reset_exodus_data calls within a single test run.
	our $RESET_EXODUS_SEQ //= 0;
	$RESET_EXODUS_SEQ++;
	my $timestamp = exists $overrides{timestamp}
		? delete $overrides{timestamp}
		: sprintf('20241206%06d', $RESET_EXODUS_SEQ);
	my $state = ($action eq 'deploy') ? 'deployed' : 'terminated';
	my $reason = exists $overrides{reason} ? $overrides{reason} : 'test';
	my $deploy_path = $env->exodus_base.'/deployments/'.$timestamp;
	$env->vault->query('set', $deploy_path,
		"state=$state",
		"genesis_version=$Genesis::VERSION",
		"started=2024-12-06 01:23:45 +0000",
		"completed=2024-12-06 11:23:58 +0000",
		"timestamp=$timestamp",
		"sequence=1",
		"reason=$reason",
	);
	$env->vault->set($env->exodus_base, 'sequence', 1);

	# Set up deployment cache.  A finished deploy leaves no log or state in
	# it, because the deploy archives both and cleans up, so neither is
	# seeded and a terminate has to bring its own.
	my $filemap = $env->deployment_cache_setup('preserve');
	mkfile_or_fail($filemap->{$_}, "Contents of $_ file")
		for (grep {! -f $filemap->{$_}} grep {!/^(?:deploy_log|state)$/} keys %$filemap);

	$env->deployments->reset;
	delete $env->{deployment_state};
}

# deployment_lookup - test helper wrapping the DeploymentManager API
# scalar context returns the count of all deployments;
# 'latest' returns the most recent deployment as a plain hashref.
sub deployment_lookup {
	my ($env, $what) = @_;
	my @all = $env->deployments->all;
	return scalar(@all) unless defined $what;
	return undef unless @all;
	if ($what eq 'latest') {
		my $d = $all[0];
		my %h = %{$d->{data}};
		# Convert Time::Piece objects back to strings for easy comparison
		$h{completed} = $h{completed}->strftime('%Y-%m-%d %H:%M:%S %z')
			if ref($h{completed}) eq 'Time::Piece';
		$h{started} = $h{started}->strftime('%Y-%m-%d %H:%M:%S %z')
			if ref($h{started}) eq 'Time::Piece';
		$h{timestamp} = $d->{timestamp};
		return \%h;
	}
	return undef;
}

sub reset_secrets {
	my ($env) = @_;
	note "-- resetting secrets for ".$env->name;
	$env->{__secrets_plan} = undef;
	$env->{__secrets_store} = undef;
  $env->vault->set($env->secrets_base.'super_secrets','password', 'super-secret-password');
	quietly {$env->add_secrets()};
}

subtest 'terminate workflow' => sub {
	plan tests => 16;

	my $vault_target = vault_ok;
	Service::Vault->clear_all();

	my $top = Genesis::Top->create(workdir, 'terminate-test', vault => $VAULT_URL, minimum_version => '3.1.0');
	cp_kit('t/src/simple', $top);
	put_file $top->path("termination-test.yml"), <<EOF;
---
kit:
  name:   dev
  version: latest
  features: []
  overrides:
    certificates:
      base:
        test_cert:
          ca:
            valid_for: 1h
          server:
            names:
            - test-server-cert
            valid_for: 1h
    credentials:
      base:
        test_cred:
          username: uuid
          password: random 40
    provided:
      base:
        super_secrets:
          type: generic
          keys:
            password:
              prompt: "Enter the super secret password"
              type: string

genesis:
  env: termination-test
  bosh_env: standalone
  min_version: 3.1.0
EOF

	put_file $top->path(".cloud.yml"), "--- {}\n# not really a cloud config, but close enough\n";

	my $env;
	lives_ok {
		$env = $top->load_env('termination-test')
	} "termination test environment loaded";

	# Setup secrets in the vault
	quietly {
		lives_ok {
			$env->vault->set($env->secrets_base.'super_secrets', 'password', 'super-secret-password');
			$env->add_secrets();
		} "secrets added to vault";
	};

	# Configure env for testing
	# manifest_store() reads 'manifest_store' (not 'genesis.manifest_store') from config
	$env->top->config->set('manifest_store','hybrid');
	$env->use_config($top->path(".cloud.yml"));
	$Genesis::VERSION = '3.1.0-rc.20';

	# Write BOSH director exodus data to vault so that $env->bosh has exodus_path set.
	# Without this, get_network_claims() in terminate() dies with "No exodus path set for
	# BOSH director" because from_alias() (the fallback) creates a director without exodus_path.
	quietly {
		$env->vault->query('set', 'secret/exodus/standalone/bosh',
			'kit_name=bosh',
			'url=https://127.0.0.1:25555',
			'admin_username=admin',
			'admin_password=admin',
			'ca_cert=test-cert-placeholder',
		);
	};
	# Clear the memoized bosh object so it gets re-created from vault (with exodus_path set)
	delete $env->{__bosh};

	# ------------------------------------------------------------------
	# Subtest 1 (preserved): missing or terminated exodus status
	# ------------------------------------------------------------------
	subtest "missing or terminated exodus status" => sub {
		plan tests => 26;

		# Test that a nonexistent deployment warns and exits
		my ($stdout,$stderr) = output_from {
			not_ok(
				$env->terminate('force' => 0, 'noprompt' => 1), "terminate exits when no prior deployment found"
			)
		};
		like($stderr, qr/No exodus data found for termination-test; may not exist./, "terminate warns when no prior deployment found");
		like($stderr, qr/Cowardly refusing to terminate.  Use --force to attempt anyway./, "terminate refses to terminate, but suggests --force to override");

		# This test needs the manifest store to be in hybrid mode
		is($env->manifest_store, 'hybrid', "manifest store set to hybrid mode");

		# Setup an existing terminated exodus entry by writing directly to vault
		# (avoids vault re-authentication issues with update_deployment_exodus)
		quietly {
			lives_ok {
				is($env->deployment_state, 'undeployed', "deployment status is 'undeployed'");
				reset_exodus_data($env, reason => 'initial deployment');
				is($env->deployment_state, 'deployed', "deployment status is 'deployed'");

				# Write terminate audit directly to vault with a 2025 timestamp
				# (newer than the 2024 deploy timestamp, so it sorts first)
				my $term_ts = '20250102173415';
				$env->vault->query('set', $env->exodus_base.'/deployments/'.$term_ts,
					'state=terminated',
					"genesis_version=$Genesis::VERSION",
					'started=2025-01-02 17:34:05 +0000',
					'completed=2025-01-02 17:34:15 +0000',
					"timestamp=$term_ts",
					'sequence=2',
					'reason=shenanigans',
					'user.shell=sus-agent',
				);
				# Remove the main exodus keys (terminate clears them)
				$env->vault->query('rm', $env->exodus_base, '-f');
				$env->deployments->reset;
				delete $env->{deployment_state};

				is($env->deployment_state, 'terminated', "deployment status is 'terminated'");
			} "can build a terminated exodus entry";
		};

		# Test that a terminated deployment warns and exits
		($stdout,$stderr) = output_from {
			not_ok(
				$env->terminate('force' => 0, 'noprompt' => 1),
				"terminate exits when prior deployment is terminated"
			);
		};

		like($stderr, qr/Environment termination-test has already been terminated/, "terminate warns when prior deployment is terminated");
		like($stderr, qr/terminated by sus-agent/, "terminate reports who terminated the environment");
		like($stderr, qr/on 2025-01-02\s+at\s+17:34:15/, "terminate reports when the environment was terminated");
		like($stderr, qr/for reason: 'shenanigans'/, "terminate reports why the environment was terminated");
		like($stderr, qr/Cowardly refusing to terminate.  Use --force to attempt anyway./, "terminate refses to terminate, but suggests --force to override");

		# Force terminate a terminated deployment
		($stdout,$stderr) = output_from {
			ok(
				$env->terminate(
					force => 1, noprompt => 1, reason => 'forced termination'
				), "terminate command executed successfully"
			);
		};
		like($stderr, qr/Environment termination-test has already been terminated/, "forced terminate warns when prior deployment is terminated");
		like($stderr, qr/terminated by sus-agent/, "forced terminate reports who terminated the environment");
		like($stderr, qr/on 2025-01-02\s+at\s+17:34:15/, "forced terminate reports when the environment was terminated");
		like($stderr, qr/for reason: 'shenanigans'/, "forced terminate reports why the environment was terminated");
		like($stderr, qr/Forcing termination anyway.../, "forced terminate forces termination of a terminated deployment");

		# Test that exodus was updated - after termination, the main exodus keys
		# are cleared.  exodus_lookup returns undef OR an empty hash because the
		# /deployments sub-path still exists under the base path.
		my $exodus = $env->exodus_lookup();
		ok(!defined($exodus) || !keys(%$exodus), "exodus entry was removed");
		is(scalar(deployment_lookup($env)), 3, "new terminated deployment entry was created");
		is($env->deployment_state, 'terminated', "exodus entry has a termination time");

		my $last_deployment = deployment_lookup($env, 'latest');
		my $termination_time = Time::Piece->strptime($last_deployment->{completed}, '%Y-%m-%d %H:%M:%S %z');
		my $time_diff = Time::Piece->new - $termination_time;
		ok($time_diff < 60, "exodus entry was updated within the last minute");
		is($last_deployment->{user}{shell}, $ENV{USER}, "exodus entry has an updated terminated_by field");
		is($last_deployment->{reason}, 'forced termination', "exodus entry has an updated terminated_reason field");
	};

	# ------------------------------------------------------------------
	# Subtest 2 (preserved): dry-run
	# ------------------------------------------------------------------
	subtest "dry-run" => sub {
		plan tests => 11;

		reset_exodus_data($env);
		reset_secrets($env);
		my $original_exodus = $env->exodus_lookup();

		# Test that calls to 'genesis terminate' are successful
		my ($out) = combined_from {
			lives_ok {
				local $ENV{GENESIS_NO_UTF8} = 1;
				$env->terminate('dryrun' => 1,
					'resources' => 1,
					'secrets' => 1,
					'user_secrets' => 1,
					'credhub' => 1,
					'networking' => 1,
					flags => '--dry-run'
				)
			} "genesis terminate command executed successfully";
		};
		$out =~ s/\s+$ENV{GENESIS_BOSH_COMMAND}\s+/ <test-bosh> /msg;
		$out =~ s/\r//g; # bosh mock output has \r\n line endings... for some reason???

		eq_or_diff($out, <<'EOF',"genesis terminate output is correct (dryrun, cleanup secrets and resources)");

[termination-test/terminate-test] terminating deployed environment... (dry-run)

[termination-test/terminate-test] deleting deployment...

[DRYRUN] would execute <test-bosh> delete-deployment -d termination-test-terminate-test on standalone BOSH director.

[termination-test/terminate-test] cleaning up any unused resources...

[DRYRUN] would execute <test-bosh> clean-up --all on standalone BOSH director, resulting in the removal of the following resources:
bosh
-n
clean-up
--all
--dry-run
--tty

[WARNING] The contents above is a summary of the resources currently unused by any deployment. Further resources may become unused once this environment is actually terminated.

[termination-test/terminate-test] gathering list of associated items for cleanup... done

[DRYRUN] no config files found to remove.

[DRYRUN] no network claims found to release.

[DRYRUN] would remove the following generated and user-provided secrets:
           * /secret/termination/test/terminate-test/super_secrets:password
           * /secret/termination/test/terminate-test/test_cert/ca
           * /secret/termination/test/terminate-test/test_cert/server
           * /secret/termination/test/terminate-test/test_cred:password
           * /secret/termination/test/terminate-test/test_cred:username
EOF

		# Confirm the secrets did not get removed from the vault
		my @secrets = map {$_->path} grep {$_->exists} $env->secrets_plan->secrets;
		is(scalar(@secrets), 5, "all secrets still in from vault");
		is(scalar(deployment_lookup($env)), 1, "no new deployment entry was created");
		is($env->deployment_state, 'deployed', "deployment status is still 'deployed'");
		cmp_deeply(scalar($env->exodus_lookup()), $original_exodus, "exodus entry was not modified");

		# Dry-run with keep user secrets and resources
		($out) = combined_from {
			lives_ok {
				local $ENV{GENESIS_NO_UTF8} = 1;
				$env->terminate(
					'dryrun' => 1,
					'resources' => 0,
					'secrets' => 1,
					'user_secrets' => 0,
					'credhub' => 1,
					'networking' => 0,
					flags => '--dry-run --no-user-secrets --no-resources --no-networking'
				);
			} "genesis terminate command executed successfully";
		};
		$out =~ s/\s+$ENV{GENESIS_BOSH_COMMAND}\s+/ <test-bosh> /msg;
		$out =~ s/\r//g; # bosh mock output has \r\n line endings... for some reason???

		eq_or_diff($out, <<'EOF',"genesis terminate output is correct (dryrun, keep secrets and resources)");

[termination-test/terminate-test] terminating deployed environment... (dry-run)

[termination-test/terminate-test] deleting deployment...

[DRYRUN] would execute <test-bosh> delete-deployment -d termination-test-terminate-test on standalone BOSH director.

[DRYRUN] would keep any unused resources on the standalone BOSH director.

[termination-test/terminate-test] gathering list of associated items for cleanup... done

[DRYRUN] no config files found to remove.

[DRYRUN] no network claims found to release.

[DRYRUN] would keep the following user-provided secrets:
           * /secret/termination/test/terminate-test/super_secrets:password

[DRYRUN] would remove the following generated secrets:
           * /secret/termination/test/terminate-test/test_cert/ca
           * /secret/termination/test/terminate-test/test_cert/server
           * /secret/termination/test/terminate-test/test_cred:password
           * /secret/termination/test/terminate-test/test_cred:username
EOF

		is(scalar(deployment_lookup($env)), 1, "no new deployment entry was created");
		is($env->deployment_state, 'deployed', "deployment status is still 'deployed'");
		cmp_deeply(scalar($env->exodus_lookup()), $original_exodus, "exodus entry was not modified");

	};

	# ------------------------------------------------------------------
	# Subtest 3 (preserved): terminating a deployed environment
	# ------------------------------------------------------------------
	subtest "terminating a deployed environment" => sub {
		plan tests => 10;

		reset_exodus_data($env);
		reset_secrets($env);

		# Full run with --force and --yes
		my ($out) = combined_from {
			lives_ok {
				local $ENV{GENESIS_NO_UTF8} = 1;
				$env->terminate(
					'force' => 1, 'noprompt' => 1,
					'reason' => 'forced termination',
					'flags' => '--force --no-user-secrets --yes',
					'resources' => 1,
					'secrets' => 1,
					'user_secrets' => 0,
					'credhub' => 1,
					'networking' => 1,
					);
			} "genesis terminate command executed successfully";
		};
		$out =~ s/\r//g; # bosh mock output has \r\n line endings... for some reason???

		# With interactive => 0 (monkey-patched for test env), the bosh mock
		# output is captured internally by run() rather than echoed to combined
		# output, so we match only the Genesis notification lines.
		like($out, qr/terminating deployed environment/, "output mentions terminating");
		like($out, qr/deleting deployment/, "output mentions deleting deployment");
		like($out, qr/removing generated secrets/, "output mentions removing secrets");
		like($out, qr/completed \[4 removed/, "output reports 4 secrets removed");

		# Confirm the secrets got removed from the vault
		my @secrets = map {$_->path} grep {$_->exists} $env->secrets_plan->secrets;
		is(scalar(@secrets), 1, "all generated secrets removed from vault");

		# Confirm the environment is reported terminated in exodus
		is(scalar(deployment_lookup($env)), 2, "new terminated deployment entry was created");
		is($env->deployment_state, 'terminated', "deployment status is now 'terminated'");
		my $_ex = scalar($env->exodus_lookup());
		ok(!defined($_ex) || !keys(%$_ex), "exodus entry was cleared");
		my $latest = deployment_lookup($env, 'latest');
		cmp_deeply($latest, superhashof({
			'started'         => re(qr/\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} \+\d{4}/),
			'completed'       => re(qr/\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} \+\d{4}/),
			'reason'          => 'forced termination',
			'sequence'        => 2,
			'action'          => 'terminate',
			'result'          => 'success',
			'flags'           => '--force --no-user-secrets --yes',
			'genesis_version' => $Genesis::VERSION,
			'kit'             => superhashof({
				name    => 'dev',
				version => 'latest',
				id      => 'simple/in-development (dev)',
			}),
			'user' => superhashof({
				'shell' => $ENV{USER},
			}),
			'timestamp' => $latest->{completed} =~ s/ \+\d{4}//r =~ s/[^\d]//gr,
		}), "deployment audit entry was added correctly");
	};

	# ------------------------------------------------------------------
	# Subtest 4 (new): deployment state transitions through full lifecycle
	# ------------------------------------------------------------------
	subtest "deployment state transitions through full lifecycle" => sub {
		plan tests => 12;

		# Reset to a clean slate for this subtest
		$env->vault->clear($env->exodus_base, 1);
		$env->deployments->reset();

		# Step 1: environment starts undeployed
		is(
			$env->deployment_state, 'undeployed',
			"initial state is 'undeployed'"
		);
		is(
			$env->deployments->current_state, 'undeployed',
			"DeploymentManager::current_state agrees: 'undeployed'"
		);

		# Step 2: simulate a successful deploy by writing exodus / audit data
		reset_exodus_data($env, reason => 'lifecycle test deploy');
		reset_secrets($env);

		is(
			$env->deployment_state, 'deployed',
			"state transitions to 'deployed' after reset_exodus_data"
		);
		is(
			$env->deployments->current_state, 'deployed',
			"DeploymentManager::current_state agrees: 'deployed'"
		);

		# DeploymentManager::latest_successful should return the deploy record
		my $successful = $env->deployments->latest_successful(action => 'deploy');
		ok(defined $successful, "latest_successful(action => 'deploy') returns a record");
		SKIP: {
			skip "no successful deploy record to inspect", 1 unless defined $successful;
			is(
				$successful->action, 'deploy',
				"latest successful deploy record has action 'deploy'"
			);
		}

		# Step 3: terminate the environment
		quietly {
			lives_ok {
				$env->terminate(
					force    => 1,
					noprompt => 1,
					reason   => 'lifecycle transition test',
					flags    => '--force --yes',
					resources    => 0,
					secrets      => 0,
					user_secrets => 0,
					credhub      => 0,
					networking   => 0,
				);
			} "terminate succeeds during lifecycle transition test";
		};

		is(
			$env->deployment_state, 'terminated',
			"state transitions to 'terminated' after terminate()"
		);
		is(
			$env->deployments->current_state, 'terminated',
			"DeploymentManager::current_state agrees: 'terminated'"
		);

		# Verify audit trail has both deploy and terminate records
		my @all_deployments = $env->deployments->all();
		my $deploy_count    = scalar(grep { $_->lookup('action') eq 'deploy'    } @all_deployments);
		my $terminate_count = scalar(grep { $_->lookup('action') eq 'terminate' } @all_deployments);

		cmp_ok($deploy_count,    '>=', 1, "at least one deploy record exists in audit trail");
		cmp_ok($terminate_count, '>=', 1, "at least one terminate record exists in audit trail");

		# Confirm exodus is cleared after termination (the main exodus keys are
		# removed; only deployment sub-paths may remain)
		my $_ex2 = scalar($env->exodus_lookup());
		ok(!defined($_ex2) || !keys(%$_ex2),
			"exodus entry is cleared following termination");
	};

	# ------------------------------------------------------------------
	# Subtest 5 (new): reason policy enforcement on terminate
	# ------------------------------------------------------------------
	subtest "reason policy enforcement on terminate" => sub {
		plan tests => 7;

		# Reset to deployed state
		reset_exodus_data($env, reason => 'policy enforcement test deploy');
		reset_secrets($env);

		is(
			$env->deployment_state, 'deployed',
			"environment is deployed before policy tests begin"
		);

		# ------ sub-case A: no policy configured (default) ------
		# Ensure the config has no policy set (the default is 0 / falsy)
		$env->top->config->set('deployment_change_reason_required_size', 0);
		# Invalidate the memoized policy so the new config value is picked up
		delete $env->{__deployment_change_reason_required_size_policy};

		my ($stdout, $stderr) = output_from {
			ok(
				$env->terminate(
					force    => 1,
					noprompt => 1,
					reason   => '',   # empty reason is fine when no policy
					flags    => '--force --yes',
					resources    => 0,
					secrets      => 0,
					user_secrets => 0,
					credhub      => 0,
					networking   => 0,
				),
				"terminate succeeds with empty reason when no policy is set"
			);
		};

		# ------ Reset state ------
		reset_exodus_data($env, reason => 'policy enforcement test re-deploy');
		reset_secrets($env);

		# ------ sub-case B: policy requires minimum 10 characters ------
		$env->top->config->set('deployment_change_reason_required_size', 10);
		delete $env->{__deployment_change_reason_required_size_policy};

		# Attempt with a reason that is too short
		my $short_reason = 'short';   # only 5 characters
		dies_ok {
			$env->terminate(
				force    => 1,
				noprompt => 1,
				reason   => $short_reason,
				flags    => '--force --yes',
				resources    => 0,
				secrets      => 0,
				user_secrets => 0,
				credhub      => 0,
				networking   => 0,
			);
		} "terminate dies when reason is shorter than policy minimum";

		# Verify state was not changed (terminate bailed before acting)
		is(
			$env->deployment_state, 'deployed',
			"environment remains deployed after bailed terminate"
		);

		# ------ sub-case C: policy satisfied with sufficient reason ------
		my $long_reason = 'this reason is definitely long enough';
		quietly {
			lives_ok {
				$env->terminate(
					force    => 1,
					noprompt => 1,
					reason   => $long_reason,
					flags    => '--force --yes',
					resources    => 0,
					secrets      => 0,
					user_secrets => 0,
					credhub      => 0,
					networking   => 0,
				);
			} "terminate succeeds when reason satisfies policy minimum";
		};

		is(
			$env->deployment_state, 'terminated',
			"environment is terminated after policy-compliant terminate"
		);

		# Verify the reason was recorded in the audit entry
		my $latest = deployment_lookup($env, 'latest');
		is(
			$latest->{reason}, $long_reason,
			"termination reason is recorded in deployment audit entry"
		);

		# ------ Cleanup: restore policy to default ------
		$env->top->config->set('deployment_change_reason_required_size', 0);
		delete $env->{__deployment_change_reason_required_size_policy};
	};

	# ------------------------------------------------------------------
	# Subtest 6: every terminate attempt writes its record
	# ------------------------------------------------------------------
	# A bail inside the terminate is caught and handed back as the third
	# value, so a test can read the error rather than lose the process.
	my $terminate = sub {
		my (%o) = @_;
		my ($rc, $err);
		my $out = combined_from {
			local $ENV{GENESIS_NO_UTF8} = 1;
			$rc = eval { $env->terminate(
				force        => 1,
				noprompt     => 1,
				reason       => 'record test',
				flags        => '--force --yes',
				resources    => 0,
				secrets      => 0,
				user_secrets => 0,
				credhub      => 0,
				networking   => 0,
				%o,
			) };
			$err = $@;
		};
		$env->deployments->reset;
		delete $env->{deployment_state};
		return ($rc, $out, $err);
	};
	my $cache = $env->top->path('.genesis/deploy-cache/'.$env->name);
	my $newest = sub { ($env->deployments->all)[0] };
	my $log_of = sub {
		my ($record) = @_;
		return (grep {$_ eq 'log'} $record->artifact_types) ? $record->artifact('log') : '';
	};

	subtest "terminate writes its record" => sub {
		plan tests => 8;

		subtest "director terminate writes a successful terminate record" => sub {
			plan tests => 8;
			reset_exodus_data($env, reason => 'record test deploy');
			my ($rc) = $terminate->();
			ok($rc, "the terminate succeeds");
			my $record = $newest->();
			is($record->action, 'terminate', "the newest record is the terminate");
			ok($record->succeeded, "and it succeeded");
			my @types = $record->artifact_types;
			ok((grep {$_ eq 'log'} @types), "it archives the terminate's log");
			ok(!(grep {$_ eq 'state'} @types), "and no state, since a director env has none");
			like($log_of->($record), qr/^bosh exit code: 0$/m, "the log ends with the bosh exit code");
			like($log_of->($record), qr/^Outcome: Termination succeeded\.$/m, "and the outcome");
			is($record->lookup('delete_rc'), 0, "the record keeps the delete's exit code");
		};

		subtest "director terminate leaves no deploy cache" => sub {
			plan tests => 2;
			reset_exodus_data($env, reason => 'record test deploy');
			ok(-d $cache, "the deploy has left a cache behind");
			$terminate->();
			ok(!-d $cache, "the terminate removes it");
		};

		subtest "a failed delete-deployment writes a failed record and returns false" => sub {
			plan tests => 12;
			reset_exodus_data($env, reason => 'record test deploy');
			my $count = scalar(deployment_lookup($env));
			my $failing = workdir.'/failing-bosh';
			put_file($failing, <<EOS);
#!/bin/bash
if [[ " \$* " == *" delete-deployment "* ]] ; then
  echo "Deleting deployment: director said no"
  exit 1
fi
exec $ENV{GENESIS_BOSH_COMMAND} "\$@"
EOS
			chmod(0755, $failing);
			my ($rc, $out) = do {
				local $ENV{GENESIS_BOSH_COMMAND} = $failing;
				$terminate->();
			};
			ok(defined($rc) && !$rc, "the terminate returns false");
			is(scalar(deployment_lookup($env)), $count + 1, "a record is written");
			my $record = $newest->();
			is($record->action, 'terminate', "the newest record is the terminate");
			ok(!$record->succeeded, "and it failed");
			like($record->error, qr/Termination failed/, "its error says the termination failed");
			like($record->error, qr/exited 1\b/, "and names the bosh exit code");
			unlike($record->error, qr/HASH\(0x/, "not a hash reference");
			like($log_of->($record), qr/^bosh exit code: 1$/m, "the log archives the failed delete");
			is($env->deployment_state, 'deployed', "the environment still reads as deployed");
			is($record->lookup('delete_rc'), 1, "the record keeps the delete's exit code");
			my $read_log = sprintf("genesis %s info %s --print-artifact log", $env->name, $record->timestamp);
			like($record->error, qr/\Q$read_log\E/, "its error names the record that holds the log");
			like($out, qr/\Q$read_log\E/, "and so does what the terminate prints");
		};

		subtest "terminate on a no-hook director env records its refusal" => sub {
			plan tests => 5;
			reset_exodus_data($env, reason => 'record test deploy');
			my $count = scalar(deployment_lookup($env));
			no warnings 'redefine';
			local *Genesis::Env::is_bosh_director = sub { 1 };
			throws_ok {
				quietly { $env->terminate(force => 0, noprompt => 1, reason => 'record test') };
			} qr/Cowardly refusing to terminate a BOSH director environment/,
				"the terminate refuses";
			$env->deployments->reset;
			is(scalar(deployment_lookup($env)), $count + 1, "a record is written");
			my $record = $newest->();
			ok(!$record->succeeded, "it is a failed terminate");
			is_deeply([$record->artifact_types], [], "and it archives nothing");
			like($record->error, qr/no terminate hook/, "its error gives the reason");
		};

		subtest "a dry run writes no record" => sub {
			plan tests => 2;
			reset_exodus_data($env, reason => 'record test deploy');
			my $count = scalar(deployment_lookup($env));
			my ($rc) = $terminate->(dryrun => 1);
			ok($rc, "the dry run succeeds");
			is(scalar(deployment_lookup($env)), $count, "and writes no record");
		};

		subtest "the local state copy is removed in every store" => sub {
			plan tests => 3;
			reset_exodus_data($env, reason => 'record test deploy');
			$env->top->config->set('manifest_store', 'exodus');
			mkdir_or_fail($env->path('.genesis/manifests')) unless -d $env->path('.genesis/manifests');
			my $state = $env->path('.genesis/manifests/'.$env->name.'-state.json');
			my $manifest = $env->path('.genesis/manifests/'.$env->name.'.yml');
			put_file($state, "{}\n");
			put_file($manifest, "--- {}\n");
			my ($rc) = $terminate->();
			$env->top->config->set('manifest_store', 'hybrid');
			ok($rc, "the terminate succeeds");
			ok(!-f $state, "the local state copy is removed");
			ok(-f $manifest, "the local manifest copy keeps its rule for an exodus store");
			unlink $manifest;
		};

		# The delete has gone through when the secrets are removed, so a
		# removal that fails still leaves a terminated environment, and the
		# record, the exodus data, and the local state copy say so.  The
		# terminate stops with an error that names what is left and the
		# command that finishes it, and never returns to the success message.
		my $secrets_fail = sub {
			my (%o) = @_;
			reset_exodus_data($env, reason => 'record test deploy');
			reset_secrets($env);
			$env->top->config->set('manifest_store', 'exodus');
			mkdir_or_fail($env->path('.genesis/manifests')) unless -d $env->path('.genesis/manifests');
			my $state = $env->path('.genesis/manifests/'.$env->name.'-state.json');
			put_file($state, "{}\n");
			my $count = scalar(deployment_lookup($env));

			no warnings 'redefine';
			local *Genesis::Env::Secrets::Plan::_remove_secrets = sub {
				return ({ok => 1, error => 1}, "generated secrets removed");
			};
			my ($rc, $err);
			my $out = combined_from {
				local $ENV{GENESIS_NO_UTF8} = 1;
				$rc = eval {
					$env->terminate(
						force        => 1,
						noprompt     => 1,
						reason       => 'record test',
						flags        => '--force --no-user-secrets --yes',
						resources    => 0,
						secrets      => 1,
						user_secrets => 0,
						credhub      => 0,
						networking   => 0,
					);
				};
				$err = $@;
			};
			$env->top->config->set('manifest_store', 'hybrid');
			$env->deployments->reset;
			delete $env->{deployment_state};

			ok(!defined($rc), "the terminate does not return to the success message");
			like("$err", qr/deployment for termination-test was deleted/i,
				"its error says the deployment was deleted");
			like("$err", qr/secrets .*were not removed/s, "and that the secrets were not removed");
			like("$err", qr/genesis termination-test remove-secrets 'type!=userprovided'/,
				"and gives the command that finishes the cleanup");
			ok(Genesis::raised($err) && ($err->exitcode // 1), "and it stops the command, which exits non-zero");
			unlike($out, qr/terminated successfully/, "no success message is printed");
			is(scalar(deployment_lookup($env)), $count + 1, "a record is written");
			my $record = $newest->();
			is($record->action, 'terminate', "the newest record is the terminate");
			is($record->result, 'post-failed', "its result says the delete succeeded and a later step failed");
			ok($record->succeeded, "so it counts as the cutoff for state lookups");
			like($record->error, qr/secrets/, "its error names the secrets");
			is($env->deployment_state, 'terminated', "the environment reads as terminated");
			my $exodus = scalar($env->exodus_lookup());
			ok(!defined($exodus) || !keys(%$exodus), "the exodus data is cleared");
			ok(!-f $state, "the local state copy is removed");
			like($log_of->($record), qr/^Outcome: Termination succeeded, but removing its generated secrets failed\.$/m,
				"and its archived log says the same");
			return $record;
		};

		subtest "a director terminate whose secrets removal fails is still recorded" => sub {
			plan tests => 15;
			$secrets_fail->();
		};

		subtest "a create-env terminate whose secrets removal fails is still recorded" => sub {
			plan tests => 16;
			require Service::BOSH::CreateEnvProxy;
			no warnings 'redefine';
			local *Genesis::Env::use_create_env = sub { 1 };
			local $env->{__bosh};
			my $deleted;
			local *Service::BOSH::CreateEnvProxy::delete_env = sub {
				my ($self, $manifest, %o) = @_;
				$deleted = -f $manifest && -f $o{state};
				unlink $o{state};
				return ("Deleting deployment... Finished", 0, undef);
			};
			my $source = bless({env => $env}, "TerminateTestSource");
			local *Genesis::Env::_terminate_state_source = sub { $source };
			$secrets_fail->();
			ok($deleted, "delete-env is handed the manifest and state");
		};
	};

	# ------------------------------------------------------------------
	# Subtest 7: where a create-env terminate finds what delete-env needs
	# ------------------------------------------------------------------
	# A create-env terminate under a test double for delete-env, which
	# notes what it was handed and removes the state file, as a full
	# delete does unless %o says otherwise.
	my $create_env_terminate = sub {
		my ($handed, %o) = @_;
		require Service::BOSH::CreateEnvProxy;
		no warnings 'redefine';
		local *Genesis::Env::use_create_env = sub { 1 };
		# A create-env environment names its IaaS; this one has none to name.
		local *Genesis::Env::iaas = sub { 'vsphere' };
		local $env->{__bosh};
		local *Service::BOSH::CreateEnvProxy::delete_env = sub {
			my ($self, $manifest, %d) = @_;
			$handed->{manifest} = -f $manifest ? main::slurp($manifest) : undef;
			$handed->{state} = -f $d{state} ? main::slurp($d{state}) : undef;
			$handed->{store} = $d{store} && -f $d{store} ? main::slurp($d{store}) : undef;
			$handed->{calls}++;
			my $rc = $o{delete_rc} // 0;
			if ($rc) {
				main::put_file($d{state}, $o{left_state}) if defined $o{left_state};
			} else {
				unlink $d{state};
			}
			return ($rc ? "Deleting deployment... failed" : "Deleting deployment... Finished", $rc, undef);
		};
		return $terminate->(%{$o{terminate} // {}});
	};
	my $local_copy = sub { $env->path('.genesis/manifests/'.$env->name.$_[0]) };

	subtest "create-env terminate state sources" => sub {
		plan tests => 3;

		subtest "repository mode hands delete-env the local state and store" => sub {
			plan tests => 5;
			reset_exodus_data($env, reason => 'record test deploy');
			reset_secrets($env);
			$env->top->config->set('manifest_store', 'repository');
			mkdir_or_fail($env->path('.genesis/manifests')) unless -d $env->path('.genesis/manifests');
			put_file($local_copy->('-state.json'), qq({"current_vm_cid":"vm-repo"}\n));
			put_file($local_copy->('-store.yml'), "store: repo\n");
			my %handed;
			my ($rc, $out, $err) = $create_env_terminate->(\%handed);
			diag("terminate died: $err") unless $rc;
			$env->top->config->set('manifest_store', 'hybrid');
			ok($rc, "the terminate succeeds");
			is($handed{state}, qq({"current_vm_cid":"vm-repo"}\n), "delete-env is handed the local state");
			is($handed{store}, "store: repo\n", "and the local store");
			ok(defined $handed{manifest}, "and a regenerated manifest");
			ok(!-f $local_copy->('-state.json'), "the local state copy is removed afterward");
			unlink $local_copy->('-store.yml');
		};

		subtest "repository mode keeps what a failed delete-env left for the next terminate" => sub {
			plan tests => 5;
			reset_exodus_data($env, reason => 'record test deploy');
			reset_secrets($env);
			$env->top->config->set('manifest_store', 'repository');
			mkdir_or_fail($env->path('.genesis/manifests')) unless -d $env->path('.genesis/manifests');
			put_file($local_copy->('-state.json'), qq({"current_vm_cid":"vm-before"}\n));
			my %handed;
			my ($rc) = $create_env_terminate->(\%handed,
				delete_rc => 1, left_state => qq({"current_vm_cid":"vm-partial"}\n));
			ok(defined($rc) && !$rc, "the failed delete-env fails the terminate");
			is(main::slurp($local_copy->('-state.json')), qq({"current_vm_cid":"vm-partial"}\n),
				"the local state copy is now what delete-env left");

			sleep 1; # Records are keyed by the second they are written in.
			%handed = ();
			($rc) = $create_env_terminate->(\%handed);
			$env->top->config->set('manifest_store', 'hybrid');
			ok($rc, "the next terminate succeeds");
			is($handed{state}, qq({"current_vm_cid":"vm-partial"}\n), "and is handed what the failed one left");
			ok(!-f $local_copy->('-state.json'), "the local state copy is removed afterward");
			unlink $local_copy->('-store.yml');
		};

		subtest "the local fallback finds the state when no record carries one" => sub {
			plan tests => 3;
			reset_exodus_data($env, reason => 'record test deploy');
			reset_secrets($env);
			mkdir_or_fail($env->path('.genesis/manifests')) unless -d $env->path('.genesis/manifests');
			put_file($local_copy->('-state.json'), qq({"current_vm_cid":"vm-local"}\n));
			my %handed;
			my ($rc) = $create_env_terminate->(\%handed);
			ok($rc, "the terminate succeeds");
			is($handed{state}, qq({"current_vm_cid":"vm-local"}\n), "delete-env is handed the local state");
			ok(!-f $local_copy->('-state.json'), "the local state copy is removed afterward");
		};
	};

	# ------------------------------------------------------------------
	# Subtest 8: a terminate that deletes nothing leaves the deploy cache
	# as it found it
	# ------------------------------------------------------------------
	# The kit's terminate hook, written into the dev kit, or taken away
	# when the code is undef.
	my $hook_file = sub { $env->kit->path('hooks/terminate'.($_[0] eq 'pm' ? '.pm' : '')) };
	my $set_hook = sub {
		my ($kind, $code) = @_;
		unlink $hook_file->($_) for qw/sh pm/;
		if (defined $code) {
			put_file($hook_file->($kind), $code);
			chmod(0755, $hook_file->($kind));
		}
		delete $env->kit->{__hook_check};
	};
	my $undeploy = sub {
		$env->vault->clear($env->exodus_base, 1);
		$env->deployments->reset;
		delete $env->{deployment_state};
	};
	# What an interrupted deploy keeps in the cache for a rejoin.
	my $interrupted_cache = sub {
		my $files = $env->deployment_cache_setup;
		put_file($files->{$_}, "kept $_\n") for qw/manifest vars state/;
		return {map {($_ => $files->{$_})} qw/manifest vars state/};
	};
	my $cache_kept = sub {
		my ($kept) = @_;
		return !grep {!-f $kept->{$_} || main::slurp($kept->{$_}) ne "kept $_\n"} keys %$kept;
	};

	subtest "terminate and the deploy cache" => sub {
		plan tests => 5;

		subtest "a refused terminate creates no deploy cache" => sub {
			plan tests => 4;
			$undeploy->();
			rmtree($cache) if -d $cache;
			my ($rc) = $terminate->(force => 0);
			ok(defined($rc) && !$rc, "an undeployed environment is refused");
			ok(!-d $cache, "and no deploy cache is left behind");

			reset_exodus_data($env, reason => 'cache test deploy');
			$terminate->();
			rmtree($cache) if -d $cache;
			($rc) = $terminate->(force => 0);
			ok(defined($rc) && !$rc, "a terminated environment is refused");
			ok(!-d $cache, "and no deploy cache is left behind");
		};

		subtest "a refused terminate leaves an interrupted deploy's cache as it was" => sub {
			plan tests => 2;
			$undeploy->();
			my $kept = $interrupted_cache->();
			my ($rc) = $terminate->(force => 0);
			ok(defined($rc) && !$rc, "the terminate is refused");
			ok($cache_kept->($kept), "and the cache still holds what the deploy left");
			rmtree($cache);
		};

		subtest "a failed before-hook creates no deploy cache" => sub {
			plan tests => 2;
			reset_exodus_data($env, reason => 'cache test deploy');
			rmtree($cache) if -d $cache;
			$set_hook->(sh => "#!/bin/bash\necho 'not today' >&2\nexit 1\n");
			my ($rc, $out, $err) = $terminate->();
			$set_hook->(sh => undef);
			ok(!$rc, "the terminate does not succeed");
			ok(!-d $cache, "and no deploy cache is left behind");
		};

		subtest "a create-env dry run leaves an interrupted deploy's cache as it was" => sub {
			plan tests => 3;
			reset_exodus_data($env, reason => 'cache test deploy');
			rmtree($cache) if -d $cache;
			my $kept = $interrupted_cache->();
			mkdir_or_fail($env->path('.genesis/manifests')) unless -d $env->path('.genesis/manifests');
			put_file($local_copy->('-state.json'), qq({"current_vm_cid":"vm-dry"}\n));
			my %handed;
			my ($rc, $out, $err) = $create_env_terminate->(\%handed, terminate => {dryrun => 1});
			diag("terminate died: $err") unless $rc;
			ok($rc, "the dry run succeeds");
			ok($cache_kept->($kept), "and the cache still holds what the deploy left");
			ok(-f $local_copy->('-state.json'), "and the local state copy is kept");
			unlink $local_copy->('-state.json');
			rmtree($cache);
		};

		subtest "a create-env dry run leaves no deploy cache when there was none" => sub {
			plan tests => 2;
			reset_exodus_data($env, reason => 'cache test deploy');
			rmtree($cache) if -d $cache;
			mkdir_or_fail($env->path('.genesis/manifests')) unless -d $env->path('.genesis/manifests');
			put_file($local_copy->('-state.json'), qq({"current_vm_cid":"vm-dry"}\n));
			my %handed;
			my ($rc, $out, $err) = $create_env_terminate->(\%handed, terminate => {dryrun => 1});
			ok($rc, "the dry run succeeds");
			ok(!-d $cache, "and no deploy cache is left behind");
			unlink $local_copy->('-state.json');
		};
	};

	# ------------------------------------------------------------------
	# Subtest 9: a terminate hook that really fails
	# ------------------------------------------------------------------
	# A kit hook that fails makes run_hook raise, so these use real hooks
	# in the dev kit: a shell hook, and a Perl hook whose before and after
	# steps answer done(0) when TERMINATE_HOOK_FAILS names them.
	my $perl_hook = <<'EOH';
package Genesis::Hook::Terminate::FailingFixture v1.0.0;
use strict;
use warnings;
use parent qw(Genesis::Hook::Terminate);
sub before_terminate { ($ENV{TERMINATE_HOOK_FAILS} // '') eq 'before' ? 0 : 1 }
sub after_terminate  { ($ENV{TERMINATE_HOOK_FAILS} // '') eq 'after'  ? 0 : 1 }
sub failed_terminate { 1 }
1;
EOH
	# A shell hook is not told which step it runs for, so this one passes
	# the first time it runs and fails the second.
	my $ran_once = workdir.'/terminate-hook-ran';
	my $after_fails_sh = "#!/bin/bash\nif [[ -f '$ran_once' ]] ; then echo 'clean-up step failed' >&2 ; exit 1 ; fi\ntouch '$ran_once'\n";

	# What every hook failure before the delete leaves: a failed record
	# with nothing archived, an environment still deployed, and the hook's
	# own error raised.
	my $before_fails = sub {
		my (%o) = @_;
		reset_exodus_data($env, reason => 'hook test deploy');
		my $count = scalar(deployment_lookup($env));
		my ($rc, $out, $err) = $terminate->();
		ok(!defined($rc), "the terminate does not return");
		like("$err", qr/Could not run 'terminate' hook successfully/, "it raises the hook's own error");
		is(scalar(deployment_lookup($env)), $count + 1, "a record is written");
		my $record = $newest->();
		is($record->action, 'terminate', "the newest record is the terminate");
		ok(!$record->succeeded, "it is a failed terminate");
		is_deeply([$record->artifact_types], [], "and it archives nothing");
		like($record->error, qr/termination hook failed before anything was deleted/i, "its error says nothing was deleted");
		like($record->error, qr/Could not run 'terminate' hook/, "and carries the hook's error");
		is($env->deployment_state, 'deployed', "the environment still reads as deployed");
	};

	# What every failure after a delete that went through leaves: a
	# post-failed record, cleared exodus data, no local state copy, and an
	# error that says the deployment was deleted.
	my $after_fails = sub {
		my (%o) = @_;
		reset_exodus_data($env, reason => 'hook test deploy');
		mkdir_or_fail($env->path('.genesis/manifests')) unless -d $env->path('.genesis/manifests');
		my $state = $env->path('.genesis/manifests/'.$env->name.'-state.json');
		put_file($state, "{}\n");
		my $count = scalar(deployment_lookup($env));
		my ($rc, $out, $err) = $terminate->();
		ok(!defined($rc), "the terminate does not return to the success message");
		like("$err", qr/deployment for termination-test was deleted/i, "its error says the deployment was deleted");
		like("$err", $o{error}, "and carries the error of the step that failed");
		ok(Genesis::raised($err) && ($err->exitcode // 1), "and it stops the command, which exits non-zero");
		unlike($out, qr/terminated successfully/, "no success message is printed");
		is(scalar(deployment_lookup($env)), $count + 1, "a record is written");
		my $record = $newest->();
		is($record->result, 'post-failed', "its result says the delete succeeded and a later step failed");
		is($record->lookup('delete_rc'), 0, "and it keeps the delete's exit code");
		like($record->error, $o{error}, "its error carries the step's error");
		my $read_log = sprintf("genesis %s info %s --print-artifact log", $env->name, $record->timestamp);
		like("$err", qr/\Q$read_log\E/, "the console error names the record that holds the log");
		is($env->deployment_state, 'terminated', "the environment reads as terminated");
		my $exodus = scalar($env->exodus_lookup());
		ok(!defined($exodus) || !keys(%$exodus), "the exodus data is cleared");
		ok(!-f $state, "the local state copy is removed");
		return $record;
	};

	subtest "a terminate hook that fails" => sub {
		plan tests => 7;

		subtest "a shell before-hook that exits non-zero is recorded" => sub {
			plan tests => 9;
			$set_hook->(sh => "#!/bin/bash\necho 'not today' >&2\nexit 1\n");
			$before_fails->();
			$set_hook->(sh => undef);
		};

		subtest "a Perl before-hook that answers done(0) is recorded" => sub {
			plan tests => 9;
			$set_hook->(pm => $perl_hook);
			local $ENV{TERMINATE_HOOK_FAILS} = 'before';
			$before_fails->();
			$set_hook->(pm => undef);
		};

		subtest "a dry run whose before-hook fails raises its error and records nothing" => sub {
			plan tests => 3;
			reset_exodus_data($env, reason => 'hook test deploy');
			my $count = scalar(deployment_lookup($env));
			$set_hook->(sh => "#!/bin/bash\necho 'not today' >&2\nexit 1\n");
			my ($rc, $out, $err) = $terminate->(dryrun => 1);
			$set_hook->(sh => undef);
			ok(!defined($rc), "the dry run does not return");
			like("$err", qr/Could not run 'terminate' hook successfully/, "it raises the hook's own error");
			is(scalar(deployment_lookup($env)), $count, "and writes no record");
		};

		subtest "a shell after-hook that fails once the delete went through" => sub {
			plan tests => 14;
			unlink $ran_once;
			$set_hook->(sh => $after_fails_sh);
			my $record = $after_fails->(error => qr/Could not run 'terminate' hook successfully/);
			$set_hook->(sh => undef);
			unlink $ran_once;
			like($log_of->($record), qr/^Outcome: Termination succeeded, but .*hook.* failed\.$/m,
				"the archived log says the delete succeeded and the hook failed");
		};

		subtest "a Perl after-hook that answers done(0) once the delete went through" => sub {
			plan tests => 13;
			$set_hook->(pm => $perl_hook);
			local $ENV{TERMINATE_HOOK_FAILS} = 'after';
			$after_fails->(error => qr/Could not run 'terminate' hook successfully/);
			$set_hook->(pm => undef);
		};

		subtest "a clean-up step that dies once the delete went through" => sub {
			plan tests => 15;
			no warnings 'redefine';
			local *Genesis::Env::secrets_plan = sub { die "the secrets store went away\n" };
			my $record = $after_fails->(error => qr/the secrets store went away/);
			unlike($record->error, qr/ line \d+/, "its error leaves out where in the code it died");
			like($log_of->($record), qr/^Outcome: Termination succeeded, but .*failed\.$/m,
				"the archived log says the delete succeeded and a later step failed");
		};

		subtest "a failed after-hook leaves the clean-up undone and says so" => sub {
			plan tests => 2;
			reset_exodus_data($env, reason => 'hook test deploy');
			reset_secrets($env);
			unlink $ran_once;
			$set_hook->(sh => $after_fails_sh);
			my ($rc, $out, $err) = $terminate->(secrets => 1, flags => '--force --no-user-secrets --yes');
			$set_hook->(sh => undef);
			unlink $ran_once;
			like("$err", qr/genesis termination-test remove-secrets 'type!=userprovided'/,
				"the error gives the command that removes the secrets left");
			ok(scalar(grep {$_->exists} $env->secrets_plan->secrets), "and the secrets are still there");
		};
	};

	# ------------------------------------------------------------------
	# Subtest 10: a forced terminate of a terminated create-env environment
	# ------------------------------------------------------------------
	# A hook that notes it ran, to show whether a terminate got that far.
	my $hook_ran = workdir.'/terminate-hook-ran-at-all';
	my $noting_hook = "#!/bin/bash\ntouch '$hook_ran'\n";

	subtest "a forced terminate of a terminated create-env environment" => sub {
		plan tests => 2;

		subtest "with no state left, it says so before any hook runs and records the attempt" => sub {
			plan tests => 11;
			reset_exodus_data($env, reason => 'forced test deploy');
			reset_secrets($env);
			mkdir_or_fail($env->path('.genesis/manifests')) unless -d $env->path('.genesis/manifests');
			put_file($local_copy->('-state.json'), qq({"current_vm_cid":"vm-gone"}\n));
			my %handed;
			my ($rc) = $create_env_terminate->(\%handed);
			ok($rc, "the first terminate succeeds");
			is($env->deployment_state, 'terminated', "and the environment reads as terminated");

			my $count = scalar(deployment_lookup($env));
			# Records are keyed by the second they are written in.
			sleep 1;
			unlink $hook_ran;
			$set_hook->(sh => $noting_hook);
			my ($out, $err);
			($rc, $out, $err) = $create_env_terminate->(\%handed);
			$set_hook->(sh => undef);
			ok(defined($rc) && !$rc, "the forced terminate returns false");
			ok(!$err, "without an error");
			like($out, qr/already been terminated/, "it says the environment is already terminated");
			like($out, qr/no create-env state left/, "and that there is no state left to delete");
			ok(!-f $hook_ran, "no hook runs");
			is($handed{calls}, 1, "delete-env is not called again");
			is(scalar(deployment_lookup($env)), $count + 1, "the attempt is recorded");
			my $record = $newest->();
			ok(!$record->succeeded && !(grep {defined} $record->artifact_types),
				"as a failed terminate that archives nothing");
			like($record->error, qr/already terminated/i, "whose error says why");
		};

		subtest "with a local state copy left, it goes ahead" => sub {
			plan tests => 3;
			# The environment is terminated from the subtest before.
			put_file($local_copy->('-state.json'), qq({"current_vm_cid":"vm-again"}\n));
			my %handed;
			my ($rc, $out, $err) = $create_env_terminate->(\%handed);
			diag("terminate died: $err") unless $rc;
			ok($rc, "the forced terminate succeeds");
			is($handed{state}, qq({"current_vm_cid":"vm-again"}\n), "and delete-env is handed the state left");
			ok(!-f $local_copy->('-state.json'), "the local state copy is removed afterward");
		};
	};

	# ------------------------------------------------------------------
	# Subtest 11: a terminate whose record cannot be written
	# ------------------------------------------------------------------
	my $pending_dir = $env->top->path('.genesis/pending-terminate/'.$env->name);
	my $mode_of = sub { sprintf('%04o', (stat($_[0]))[2] & 07777) };
	# A record write that fails, as a vault that has gone away makes it.
	my $unwritable = sub {
		my ($code) = @_;
		no warnings 'redefine';
		local *Genesis::Env::Deployment::commit = sub { die "the vault has gone away\n" };
		return $code->();
	};
	my $deployed_create_env = sub {
		reset_exodus_data($env, reason => 'pending test deploy');
		reset_secrets($env);
		rmtree($pending_dir) if -d $pending_dir;
		mkdir_or_fail($env->path('.genesis/manifests')) unless -d $env->path('.genesis/manifests');
		put_file($local_copy->('-state.json'), $_[0]);
		sleep 1; # Records are keyed by the second they are written in.
	};

	subtest "a terminate whose record cannot be written" => sub {
		plan tests => 5;

		subtest "a delete that went through is recorded by the next terminate, without deleting again" => sub {
			plan tests => 22;
			$deployed_create_env->(qq({"current_vm_cid":"vm-pending"}\n));
			my $count = scalar(deployment_lookup($env));
			my %handed;
			my ($rc, $out, $err) = $unwritable->(sub { $create_env_terminate->(\%handed) });
			ok(!defined($rc), "the terminate stops");
			like("$err", qr/could not\s+record the termination/, "its error says the record was not written");
			like("$err", qr/kept the outcome/, "and that the outcome was kept");
			like("$err", qr/run genesis termination-test terminate again/, "and gives a plain terminate as the remedy");
			unlike("$err", qr/--force/, "which needs no --force");
			is(scalar(deployment_lookup($env)), $count, "no record is written");
			ok(-f "$pending_dir/record.json", "the outcome is kept");
			is($mode_of->($pending_dir), '0700', "where only the owner can read it");
			ok(!(grep {$mode_of->($_) ne '0600'} glob("$pending_dir/*")), "and every file kept is the owner's alone");

			($rc) = $terminate->(dryrun => 1);
			ok($rc, "a dry run says what would be recorded");
			ok(-f "$pending_dir/record.json" && scalar(deployment_lookup($env)) == $count, "and records nothing");

			unlink $hook_ran;
			$set_hook->(sh => $noting_hook);
			($rc, $out, $err) = $create_env_terminate->(\%handed);
			$set_hook->(sh => undef);
			diag("terminate died: $err") if $err;
			ok($rc, "the next terminate succeeds");
			is($handed{calls}, 1, "without calling delete-env again");
			ok(!-f $hook_ran, "or running any hook");
			is(scalar(deployment_lookup($env)), $count + 1, "it writes the record");
			my $record = $newest->();
			is($record->action, 'terminate', "the newest record is the terminate");
			ok($record->succeeded, "and it succeeded");
			is($record->lookup('delete_rc'), 0, "with the delete's exit code");
			ok((grep {$_ eq 'log'} $record->artifact_types), "and the log it was to archive");
			ok(!-d $pending_dir, "what was kept is removed");
			is($env->deployment_state, 'terminated', "the environment reads as terminated");
			ok(!-f $local_copy->('-state.json'), "and the local state copy is removed");
		};

		subtest "a failed delete-env is recorded with what it left, and the next terminate uses it" => sub {
			plan tests => 8;
			$deployed_create_env->(qq({"current_vm_cid":"vm-before"}\n));
			$env->top->config->set('manifest_store', 'hybrid');
			my $count = scalar(deployment_lookup($env));
			my %handed;
			my ($rc, $out, $err) = $unwritable->(sub {
				$create_env_terminate->(\%handed,
					delete_rc => 1, left_state => qq({"current_vm_cid":"vm-partial"}\n))
			});
			ok(!defined($rc), "the terminate stops");
			like("$err", qr/could not record the failed\s+attempt/, "its error says the record was not written");
			ok(-f "$pending_dir/record.json", "the outcome is kept");
			is(scalar(deployment_lookup($env)), $count, "no record is written");

			sleep 1;
			%handed = ();
			($rc, $out, $err) = $create_env_terminate->(\%handed);
			diag("terminate died: $err") if $err;
			ok($rc, "the next terminate succeeds");
			is($handed{state}, qq({"current_vm_cid":"vm-partial"}\n), "and hands delete-env what the failed one left");
			is(scalar(deployment_lookup($env)), $count + 2, "after writing the failed record, and then its own");
			ok(!-d $pending_dir, "what was kept is removed");
		};

		subtest "a deploy records a kept terminate first" => sub {
			plan tests => 4;
			$deployed_create_env->(qq({"current_vm_cid":"vm-deploy"}\n));
			my $count = scalar(deployment_lookup($env));
			my %handed;
			$unwritable->(sub { $create_env_terminate->(\%handed) });
			ok(-f "$pending_dir/record.json", "the outcome is kept");
			no warnings 'redefine';
			local *Genesis::Env::_pre_deploy = sub { 0 };
			quietly { $env->deploy(reason => 'pending test') };
			$env->deployments->reset;
			is(scalar(deployment_lookup($env)), $count + 1, "the deploy writes the terminate's record");
			ok(!-d $pending_dir, "and removes what was kept");
			is($env->deployment_state, 'terminated', "so the history reads as terminated");
			$env->deployment_cache_cleanup;
		};

		subtest "a dry-run deploy refuses while a terminate is kept" => sub {
			plan tests => 3;
			$deployed_create_env->(qq({"current_vm_cid":"vm-dry"}\n));
			my $count = scalar(deployment_lookup($env));
			my %handed;
			$unwritable->(sub { $create_env_terminate->(\%handed) });
			throws_ok {
				quietly { $env->deploy(reason => 'pending test', 'dry-run' => 1) };
			} qr/Cannot dry-run a deploy of termination-test until that termination is recorded/,
				"the dry run refuses";
			ok(-f "$pending_dir/record.json", "what was kept stays");
			is(scalar(deployment_lookup($env)), $count, "and nothing is recorded");
			rmtree($pending_dir);
		};

		subtest "with nothing kept, the remedy for a hook kit says --force" => sub {
			plan tests => 2;
			reset_exodus_data($env, reason => 'pending test deploy');
			rmtree($env->top->path('.genesis/pending-terminate'));
			# A file where the directory goes, so nothing can be kept.
			put_file($env->top->path('.genesis/pending-terminate'), "in the way\n");
			$set_hook->(sh => $noting_hook);
			my ($rc, $out, $err) = $unwritable->(sub { $terminate->() });
			$set_hook->(sh => undef);
			unlink $env->top->path('.genesis/pending-terminate');
			like($out, qr/could not keep the outcome/, "the terminate warns that nothing was kept");
			like("$err", qr/run genesis termination-test terminate --force again/, "and the remedy says --force");
		};
	};

	# ------------------------------------------------------------------
	# Subtest 12: what a terminated create-env environment hands bosh next
	# ------------------------------------------------------------------
	subtest "a create-env environment's state across a terminate" => sub {
		plan tests => 2;

		subtest "the next terminate reads a failed terminate's state from its record" => sub {
			plan tests => 10;
			# The exodus store keeps no local copy past the first terminate's
			# fallback, so the state the next terminate is handed can only
			# come from the record the failed one wrote.
			$env->top->config->set('manifest_store', 'exodus');
			reset_exodus_data($env, reason => 'record source deploy');
			reset_secrets($env);
			rmtree($pending_dir) if -d $pending_dir;
			mkdir_or_fail($env->path('.genesis/manifests')) unless -d $env->path('.genesis/manifests');
			put_file($local_copy->('-state.json'), qq({"current_vm_cid":"vm-before"}\n));
			sleep 1; # Records are keyed by the second they are written in.
			my %handed;
			my ($rc, $out, $err) = $create_env_terminate->(\%handed,
				delete_rc => 1, left_state => qq({"current_vm_cid":"vm-partial"}\n));
			ok(defined($rc) && !$rc, "the failed delete-env fails the terminate");
			my $failed = $newest->();
			ok($failed->action eq 'terminate' && !$failed->succeeded, "and writes a failed terminate record");
			is($failed->artifact('state'), qq({"current_vm_cid":"vm-partial"}\n), "which archives what delete-env left");
			is(main::slurp($local_copy->('-state.json')), qq({"current_vm_cid":"vm-before"}\n),
				"while the local copy still holds the state from before");

			sleep 1;
			%handed = ();
			($rc, $out, $err) = $create_env_terminate->(\%handed);
			$env->top->config->set('manifest_store', 'hybrid');
			diag("terminate died: $err") if $err;
			ok($rc, "the next terminate succeeds");
			is($handed{state}, qq({"current_vm_cid":"vm-partial"}\n), "and hands delete-env the state from that record");
			is($handed{manifest}, $failed->artifact('manifest'), "with the manifest from the same record");
			my $ts = $failed->timestamp;
			like($out, qr/state file comes from the failed termination of \Q$ts\E/, "and says where they came from");
			is($env->deployment_state, "terminated", "the environment reads as terminated");
			ok(!-f $local_copy->('-state.json'), "and the local state copy is removed");
		};

		subtest "the first deploy after a terminate gives create-env no state" => sub {
			plan tests => 5;
			# The history holds a failed terminate whose record carries
			# state, and then the terminate that deleted the deployment.
			$deployed_create_env->(qq({"current_vm_cid":"vm-before"}\n));
			my %handed;
			my ($rc) = $create_env_terminate->(\%handed,
				delete_rc => 1, left_state => qq({"current_vm_cid":"vm-partial"}\n));
			ok(defined($rc) && !$rc, "a failed delete-env leaves its state in a record");
			sleep 1;
			($rc) = $create_env_terminate->(\%handed);
			ok($rc && $env->deployment_state eq 'terminated', "and the next terminate deletes the deployment");

			require Service::BOSH::CreateEnvProxy;
			no warnings 'redefine';
			local *Genesis::Env::use_create_env = sub { 1 };
			local *Genesis::Env::iaas = sub { 'vsphere' };
			local $env->{__bosh};
			local *Genesis::Env::_pre_deploy = sub {
				my ($self) = @_;
				my $state = $self->{deployment_state};
				$state->{manifest_path} = $self->deployment_cache_path_lookup('manifest');
				$state->{vars_path} = $self->deployment_cache_path_lookup('vars');
				put_file($state->{manifest_path}, "--- {name: termination-test}\n");
				put_file($state->{vars_path}, "--- {}\n");
				return 1;
			};
			local *Genesis::Env::_post_deploy = sub { $_[0]->{deployment_state}{ok} };
			my (%given, $called);
			local *Service::BOSH::CreateEnvProxy::create_env = sub {
				my ($self, $manifest, %o) = @_;
				$called++;
				$given{state} = -f $o{state} ? main::slurp($o{state}) : undef;
				$given{store} = $o{store} && -f $o{store} ? main::slurp($o{store}) : undef;
				return ("Finished", 0, undef);
			};
			my ($ok, $err);
			my $out = combined_from {
				$ok = eval { $env->deploy(reason => 'first deploy after terminate', yes => 1) };
				$err = $@;
			};
			diag("deploy died: $err") if $err;
			is($called, 1, "the deploy runs bosh create-env");
			ok(!defined($given{state}), "and hands it no state, so create-env starts fresh");
			ok(!defined($given{store}) && $out !~ /Recovering the state file/,
				"and recovers nothing from before the terminate");
			$env->deployment_cache_cleanup;
			$env->deployments->reset;
			delete $env->{deployment_state};
		};
	};

	# ------------------------------------------------------------------
	# Subtest 13: a kept terminate, and what has happened since
	# ------------------------------------------------------------------
	# A kept outcome written by hand, as a terminate whose record could not
	# be written leaves it, timed now unless the row says otherwise.
	my $kept_terminate = sub {
		my (%r) = @_;
		rmtree($pending_dir) if -d $pending_dir;
		mkdir_or_fail($pending_dir);
		my $kept = {
			started   => localtime->strftime('%Y-%m-%d %H:%M:%S %z'),
			flags     => '--force --yes',
			reason    => 'kept by hand',
			delete_rc => 0,
			result    => 'success',
			timestamp => localtime->strftime('%Y%m%d%H%M%S'),
			artifacts => {},
			%r,
		};
		put_file("$pending_dir/record.json", JSON::PP->new->canonical->encode($kept));
		return $kept->{timestamp};
	};
	my $flat = sub { $_[0] =~ s/\s+/ /gr };
	my $has_secret = sub { $env->vault->has($env->secrets_base.$_[0], $_[1]) };
	my $exodus_left = sub {
		my $exodus = scalar($env->exodus_lookup('.', {}));
		return ref($exodus) eq 'HASH' && keys %$exodus;
	};
	my $cut_short = "The deployment was deleted, but removing its secrets failed afterwards: ".
		"the vault went away.  These clean-up steps did not run: removing its generated secrets.";

	subtest "a kept terminate, and what has happened since" => sub {
		plan tests => 11;

		subtest "a resources clean-up that dies after the delete is still recorded" => sub {
			plan tests => 6;
			reset_exodus_data($env, reason => 'kept test deploy');
			rmtree($pending_dir) if -d $pending_dir;
			my $count = scalar(deployment_lookup($env));
			no warnings 'redefine';
			local *Service::BOSH::Director::cleanup = sub { die "the director went away\n" };
			my ($rc, $out, $err) = $terminate->(resources => 1);
			diag("terminate died: $err") if $err;
			ok(!$err, "the terminate does not die");
			like($out, qr/the director went away/, "it shows the clean-up's error");
			is(scalar(deployment_lookup($env)), $count + 1, "a record is written");
			is($newest->()->result, 'post-failed', "and it says a step after the delete failed");
			is($env->deployment_state, 'terminated', "the environment reads as terminated");
			ok(!-d $pending_dir, "and nothing is left kept");
		};

		subtest "a copy that dies after delete-env leaves the outcome kept" => sub {
			plan tests => 6;
			$deployed_create_env->(qq({"current_vm_cid":"vm-before"}\n));
			$env->top->config->set('manifest_store', 'hybrid');
			my $stage = $env->workpath('terminate');
			my $copy = \&Genesis::Env::copy_or_fail;
			my %handed;
			my ($rc, $out, $err);
			{
				no warnings 'redefine';
				local *Genesis::Env::copy_or_fail = sub {
					die "No space left on device\n" if index($_[1], $stage) == 0;
					return $copy->(@_);
				};
				($rc, $out, $err) = $create_env_terminate->(\%handed,
					delete_rc => 1, left_state => qq({"current_vm_cid":"vm-partial"}\n));
			}
			ok(!defined($rc), "the terminate stops");
			like("$err", qr/No space left on device/, "with the copy's error");
			ok(-f "$pending_dir/record.json", "and the outcome was kept before the copy");

			sleep 1;
			%handed = ();
			($rc, $out, $err) = $create_env_terminate->(\%handed);
			diag("terminate died: $err") if $err;
			ok($rc, "the next terminate succeeds");
			is($handed{state}, qq({"current_vm_cid":"vm-partial"}\n), "and hands delete-env what the failed one left");
			ok(!-d $pending_dir, "what was kept is removed");
		};

		# What a deploy from another checkout leaves after a terminate was
		# kept here: a newer record, exodus data, and a local state copy.
		my $deployed_since = sub {
			$kept_terminate->();
			sleep 1;
			reset_exodus_data($env, reason => 'deployed elsewhere',
				timestamp => localtime(time + 2)->strftime('%Y%m%d%H%M%S'));
			mkdir_or_fail($env->path('.genesis/manifests')) unless -d $env->path('.genesis/manifests');
			put_file($local_copy->('-state.json'), qq({"current_vm_cid":"vm-live"}\n));
			return scalar(deployment_lookup($env));
		};
		my $untouched = sub {
			my ($count) = @_;
			ok(!-d $pending_dir, "the kept terminate is discarded");
			is(scalar(deployment_lookup($env)), $count, "no record is written");
			is($env->deployment_state, 'deployed', "the environment still reads as deployed");
			ok($exodus_left->(), "its exodus data is untouched");
			my $state_copy = $local_copy->('-state.json');
			is(-f $state_copy ? slurp($state_copy) : undef, qq({"current_vm_cid":"vm-live"}\n),
				"and its local state copy is kept");
		};

		subtest "a terminate discards a kept terminate that a newer deploy supersedes" => sub {
			plan tests => 8;
			my $count = $deployed_since->();
			my ($rc, $out, $err) = $terminate->();
			ok(!defined($rc), "the terminate stops");
			like($flat->("$err"), qr/deployed since/, "and says the environment was deployed since");
			like($flat->($out), qr/discard/i, "it warns that the kept terminate is discarded");
			$untouched->($count);
		};

		subtest "a deploy discards a kept terminate that a newer deploy supersedes" => sub {
			plan tests => 6;
			my $count = $deployed_since->();
			no warnings 'redefine';
			local *Genesis::Env::_pre_deploy = sub { 0 };
			my $out = combined_from { eval { $env->deploy(reason => 'kept test') } };
			$env->deployments->reset;
			delete $env->{deployment_state};
			like($flat->($out), qr/discard/i, "it warns that the kept terminate is discarded");
			$untouched->($count);
			$env->deployment_cache_cleanup;
		};

		subtest "in repository mode, newer exodus data supersedes a kept terminate" => sub {
			plan tests => 4;
			$env->top->config->set('manifest_store', 'repository');
			reset_exodus_data($env, reason => 'kept test deploy');
			$kept_terminate->();
			sleep 1;
			$env->vault->set($env->exodus_base, 'completed', localtime(time + 2)->strftime('%Y-%m-%d %H:%M:%S %z'));
			mkdir_or_fail($env->path('.genesis/manifests')) unless -d $env->path('.genesis/manifests');
			put_file($local_copy->('-state.json'), qq({"current_vm_cid":"vm-live"}\n));
			my ($rc, $out, $err) = $terminate->();
			$env->top->config->set('manifest_store', 'hybrid');
			ok(!defined($rc), "the terminate stops");
			ok(!-d $pending_dir, "the kept terminate is discarded");
			ok($exodus_left->(), "the exodus data is untouched");
			ok(-f $local_copy->('-state.json'), "and the local state copy is kept");
		};

		subtest "a kept terminate cut short after the delete has its clean-up finished" => sub {
			plan tests => 7;
			reset_exodus_data($env, reason => 'kept test deploy');
			reset_secrets($env);
			$kept_terminate->(result => 'post-failed', error => $cut_short);
			my $count = scalar(deployment_lookup($env));
			ok($has_secret->('test_cred', 'password'), "the generated secrets are there to begin with");
			my ($rc, $out, $err) = $terminate->(secrets => 1);
			diag("terminate died: $err") if $err;
			ok($rc, "the terminate succeeds");
			ok(!$has_secret->('test_cred', 'password'), "once it has removed the generated secrets");
			ok($has_secret->('super_secrets', 'password'), "and kept the user-provided ones, as it was asked");
			is(scalar(deployment_lookup($env)), $count + 1, "the kept record is written");
			is($newest->()->result, 'post-failed', "as it was kept");
			ok(!-d $pending_dir, "and nothing is left kept");
		};

		subtest "a kept terminate whose clean-up fails again stops with the command that finishes it" => sub {
			plan tests => 5;
			reset_exodus_data($env, reason => 'kept test deploy');
			reset_secrets($env);
			$kept_terminate->(result => 'post-failed', error => $cut_short);
			my $count = scalar(deployment_lookup($env));
			no warnings 'redefine';
			local *Genesis::Env::Secrets::Plan::_remove_secrets = sub {
				return ({ok => 1, error => 1}, "generated secrets removed");
			};
			my ($rc, $out, $err) = $terminate->(secrets => 1);
			ok(!defined($rc), "the terminate stops");
			like("$err", qr/genesis termination-test remove-secrets 'type!=userprovided'/,
				"and gives the command that finishes the clean-up");
			ok(Genesis::raised($err) && ($err->exitcode // 1), "so the command exits non-zero");
			is(scalar(deployment_lookup($env)), $count + 1, "the kept record is still written");
			ok(!-d $pending_dir, "and nothing is left kept");
		};

		subtest "a dry run over a kept terminate cut short lists the clean-up it would finish" => sub {
			plan tests => 3;
			reset_exodus_data($env, reason => 'kept test deploy');
			reset_secrets($env);
			$kept_terminate->(result => 'post-failed', error => $cut_short);
			my $count = scalar(deployment_lookup($env));
			my ($rc, $out, $err) = $terminate->(secrets => 1, dryrun => 1);
			like($out, qr/would remove the following generated secrets/, "it lists the secrets it would remove");
			ok(-f "$pending_dir/record.json", "and keeps what was kept");
			is(scalar(deployment_lookup($env)), $count, "and records nothing");
			rmtree($pending_dir);
		};

		subtest "a dry-run terminate refuses while a failed delete is kept" => sub {
			plan tests => 3;
			reset_exodus_data($env, reason => 'kept test deploy');
			$kept_terminate->(result => 'failed', delete_rc => 1, error => 'The delete did not finish.');
			my $count = scalar(deployment_lookup($env));
			my ($rc, $out, $err) = $terminate->(dryrun => 1);
			like($flat->("$err"), qr/Cannot dry-run a terminate of termination-test until that termination is recorded/,
				"the dry run refuses");
			ok(-f "$pending_dir/record.json", "what was kept stays");
			is(scalar(deployment_lookup($env)), $count, "and nothing is recorded");
			rmtree($pending_dir);
		};

		subtest "when only the first outcome could be kept, the remedy says so" => sub {
			plan tests => 6;
			reset_exodus_data($env, reason => 'kept test deploy');
			rmtree($pending_dir) if -d $pending_dir;
			my $copy = \&Genesis::Env::copy_or_fail;
			my ($rc, $out, $err) = $unwritable->(sub {
				no warnings 'redefine';
				local *Genesis::Env::copy_or_fail = sub {
					die "No space left on device\n" if $_[0] =~ /-output\.log$/;
					return $copy->(@_);
				};
				$terminate->();
			});
			ok(!defined($rc), "the terminate stops");
			like($out, qr/could not keep the outcome/, "it warns that the final outcome was not kept");
			like($flat->("$err"), qr/kept from right after the delete/,
				"and the remedy says the outcome kept is the one from right after the delete");
			is(decode_json(slurp("$pending_dir/record.json"))->{result}, 'post-failed', "which is what was kept");
			($rc, $out, $err) = $terminate->();
			diag("terminate died: $err") if $err;
			ok($rc, "the next terminate finishes the job");
			ok(!-d $pending_dir, "and nothing is left kept");
		};

		subtest "a log that cannot be written is not blamed on the secrets" => sub {
			plan tests => 4;
			reset_exodus_data($env, reason => 'kept test deploy');
			reset_secrets($env);
			rmtree($pending_dir) if -d $pending_dir;
			no warnings 'redefine';
			local *Genesis::Env::Secrets::Plan::_remove_secrets = sub {
				return ({ok => 1, error => 1}, "generated secrets removed");
			};
			my $save = \&Genesis::Env::_save_deploy_log;
			local *Genesis::Env::_save_deploy_log = sub {
				die "the log disk is full\n" if ($_[4] // '') =~ /secrets failed/;
				return $save->(@_);
			};
			my ($rc, $out, $err) = $terminate->(secrets => 1);
			ok(!defined($rc), "the terminate stops");
			like("$err", qr/remove-secrets/, "and gives the command that removes the secrets");
			like($newest->()->error, qr/secrets were not all removed/, "the record says the secrets were not removed");
			unlike($newest->()->error, qr/log disk is full/, "and does not give the log's error as the secrets'");
		};
	};
};

# The last deploy of a create-env environment, as the terminate reads it to
# hand its manifest and state to delete-env.
package TerminateTestSource {
	sub succeeded      { 1 }
	sub artifact_types { qw/manifest state/ }
	sub extract_artifacts_to {
		my ($self, $dir, @types) = @_;
		main::put_file($self->{env}->deployment_cache_path_lookup($_), "--- {}\n") for @types;
		return 1;
	}
}

=norun
subtest "terminating a create_env deployment with a hook" => sub {
	plan tests => 7;

	my $vault_target = vault_ok;
	Service::Vault->clear_all();

	my $top = Genesis::Top->create(workdir, 'pseudobosh', vault => $VAULT_URL, minimum_version => '3.1.0-rc.20');
	cp_kit('t/src/bosh-hooks', $top);
	put_file $top->path("my-mgmt.yml"), <<EOF;
---
kit:
	name:   dev
	version: latest
	features: []
	iaas: openstack
	scale: dev

genesis:
	env: my-mgmt
	use_create_env: true
	min_version: 3.1.0-rc.20

EOF
};
=cut

teardown_vault;
done_testing;
