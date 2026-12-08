#!/bin/bash
# Runs a window test command while a relay runs the QA driver for it, as this step's own process.
#
#   qa-driver-relay.sh <command...>
#
# A self-hosted Mac runner's Accessibility and Screen Recording grants name the runner's service
# (its externals/node), and a process started by a step inherits them. An XCUITest runner app is
# not started by the step: testmanagerd launches it, so the driver it starts has no grant on the
# runner, and every driver test fails its `permissions` check. On the macOS host and in the QA VM
# the runner app has grants of its own (scripts/qa-vm/provision.sh); a CI runner has none.
#
# So the relay listens on a Unix socket in a folder of its own, and the command runs with
# TEST_RUNNER_SYMPHONY_QA_DRIVER_RELAY naming it: xcodebuild hands the variable to the test runner
# without its prefix, and the window tests' QaDriver (macos/UITests/SymphonyWindowTests/
# WindowTestSupport.swift) then asks the relay to run each driver command. The relay, started by the
# step, runs it and so passes the step's grants on.
#
# One request per connection, one line of JSON:
#   {"driver": "<path to symphony-qa-driver>", "arguments": [...], "timeout": <seconds>}
# and one line back: {"status": <exit status>, "output": "<stdout>", "errors": "<stderr>"}.
# It runs only an executable named symphony-qa-driver; anything else gets status -1 and why.
# A driver still running after its timeout is killed (status -9). The relay stops, and its folder
# goes, when the command exits; the wrapper exits with the command's status.
# The relay is Perl (in macOS's base system, as desktop-lock.sh is); bash only hands it over.
set -uo pipefail

if [ $# -eq 0 ]; then
  echo "usage: qa-driver-relay.sh <command...>" >&2
  exit 2
fi

IFS= read -r -d '' relay <<'PERL' || true
use strict;
use warnings;
use File::Basename qw(basename);
use File::Temp qw(tempfile);
use IO::Socket::UNIX;
use JSON::PP;
use POSIX qw(:sys_wait_h);
use Socket qw(SOCK_STREAM);

my ($path) = @ARGV;
my $server = IO::Socket::UNIX->new(Type => SOCK_STREAM, Local => $path, Listen => 16)
  or die "qa-driver-relay: can't listen on $path: $!\n";
chmod 0600, $path;
$SIG{CHLD} = 'IGNORE';
$SIG{TERM} = sub { unlink $path; exit 0 };
my $json = JSON::PP->new->utf8->canonical;

sub slurp { my ($handle) = @_; seek($handle, 0, 0); local $/; my $text = <$handle>; $text // '' }

sub run_driver {
  my ($request) = @_;
  my ($driver, $arguments, $timeout) = @{$request}{qw(driver arguments timeout)};
  return { status => -1, output => '', errors => "qa-driver-relay: runs only symphony-qa-driver, not " . ($driver // 'nothing') }
    unless defined $driver && basename($driver) eq 'symphony-qa-driver' && -x $driver;
  my ($out) = tempfile(UNLINK => 1);
  my ($err) = tempfile(UNLINK => 1);
  my $pid = fork() // return { status => -1, output => '', errors => "qa-driver-relay: fork: $!" };
  if ($pid == 0) {
    open(STDIN, '<', '/dev/null');
    open(STDOUT, '>&', $out);
    open(STDERR, '>&', $err);
    exec($driver, map { "$_" } @{ $arguments || [] }) or exit 127;
  }
  my $deadline = time + ($timeout || 60);
  my $status;
  while (1) {
    my $done = waitpid($pid, WNOHANG);
    if ($done == $pid) { $status = WIFSIGNALED($?) ? -WTERMSIG($?) : WEXITSTATUS($?); last }
    if (time >= $deadline) { kill 'KILL', $pid; waitpid($pid, 0); $status = -9; last }
    select(undef, undef, undef, 0.05);
  }
  return { status => $status, output => slurp($out), errors => slurp($err) };
}

while (1) {
  my $client = $server->accept or next;
  my $pid = fork();
  if (defined $pid && $pid == 0) {
    $SIG{CHLD} = 'DEFAULT';
    my $line = <$client>;
    my $request = eval { $json->decode($line // '') };
    my $reply = ref $request eq 'HASH' ? run_driver($request) : { status => -1, output => '', errors => 'qa-driver-relay: unreadable request' };
    print {$client} $json->encode($reply), "\n";
    close $client;
    exit 0;
  }
  close $client;
}
PERL

folder=$(mktemp -d "${TMPDIR:-/tmp}/qa-driver-relay.XXXXXX")
socket="$folder/relay.sock"
/usr/bin/perl -e "$relay" "$socket" &
relay_pid=$!
finish() {
  kill "$relay_pid" 2>/dev/null
  wait "$relay_pid" 2>/dev/null
  rm -rf "$folder"
}
trap finish EXIT

for _ in $(seq 1 100); do
  [ -S "$socket" ] && break
  kill -0 "$relay_pid" 2>/dev/null || { echo "qa-driver-relay: the relay did not start" >&2; exit 1; }
  sleep 0.05
done
[ -S "$socket" ] || { echo "qa-driver-relay: the relay never listened on $socket" >&2; exit 1; }

TEST_RUNNER_SYMPHONY_QA_DRIVER_RELAY="$socket" "$@"
