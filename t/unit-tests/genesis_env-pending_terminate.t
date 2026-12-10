#!/usr/bin/env perl
# A terminate whose record cannot be written keeps its outcome, with the
# unredacted files the record was to archive, under .genesis in the
# checkout.  Those files hold credentials, so nothing that stages the
# checkout may pick them up, and a keep that fails partway must leave the
# files an earlier keep wrote as they were.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;

use Test::More;
use Test::Output;
use File::Path qw/make_path rmtree/;
use JSON::PP qw/decode_json/;

use Genesis;
use Genesis::Env;

$ENV{NOCOLOR} = 1;

my $root = workdir.'/pending-terminate-checkout';
my $dir  = "$root/.genesis/pending-terminate/test-env";
my $env  = Mock->new(_pending_terminate_dir => sub { $dir });

sub fresh_checkout {
	rmtree($root) if -d $root;
	make_path($root);
	system('git', '-C', $root, 'init', '-q') == 0 or BAIL_OUT("git init failed");
	put_file("$root/test-env.yml", "---\n");
}

sub keep {
	my ($record, $files) = @_;
	my $kept;
	my $out = combined_from { $kept = Genesis::Env::_keep_pending_terminate($env, $record, $files) };
	return ($kept, $out);
}

subtest 'what a terminate keeps stays out of git' => sub {
	fresh_checkout();
	my $state = workdir.'/pending-terminate-test-env-state.json';
	put_file($state, qq({"current_vm_cid":"vm-secret"}\n));
	my ($kept) = keep({timestamp => '20261209120000', delete_rc => 0, result => 'success'}, {state => $state});
	ok($kept && -f "$dir/record.json", 'the outcome is kept');

	system('git', '-C', $root, 'add', '-A') == 0 or fail('git add -A ran');
	my @staged = split /\n/, `git -C '$root' diff --cached --name-only`;
	ok((grep {$_ eq 'test-env.yml'} @staged), 'git add -A stages the rest of the checkout');
	is_deeply([grep {m{pending-terminate}} @staged], [], 'and stages nothing that was kept');
	my $untracked = `git -C '$root' status --porcelain --untracked-files=all`;
	unlike($untracked, qr{pending-terminate}, 'and git status does not show it as untracked');
	is(system('git', '-C', $root, 'check-ignore', '-q', '.genesis/pending-terminate/test-env/record.json'), 0,
		'git reports the kept record as ignored');
};

subtest 'a keep that fails partway leaves the earlier keep whole' => sub {
	fresh_checkout();
	my $state = workdir.'/pending-terminate-test-env-state.json';
	put_file($state, qq({"current_vm_cid":"vm-first"}\n));
	my ($kept) = keep({timestamp => '20261209120000', delete_rc => 0, result => 'post-failed'}, {state => $state});
	ok($kept, 'the first keep is written');

	# The second keep runs out of space partway through copying the state.
	put_file($state, qq({"current_vm_cid":"vm-second"}\n));
	my $out;
	{
		no warnings 'redefine';
		local *Genesis::Env::copy_or_fail = sub {
			my ($from, $to) = @_;
			open(my $fh, '>', $to) or die "open $to: $!";
			print {$fh} '{"current_vm';
			close($fh);
			die "No space left on device\n";
		};
		($kept, $out) = keep({timestamp => '20261209120000', delete_rc => 0, result => 'success'}, {state => $state});
	}
	ok(!$kept, 'the second keep fails');
	like($out, qr/could not keep the outcome/, 'and says so');
	is(slurp("$dir/pending-terminate-test-env-state.json"), qq({"current_vm_cid":"vm-first"}\n),
		'the state the first keep wrote is still whole');
	is(decode_json(slurp("$dir/record.json"))->{result}, 'post-failed', 'and so is the record that names it');
	is_deeply([glob("$dir/*.new")], [], 'and no partial file is left behind');
};

done_testing;
