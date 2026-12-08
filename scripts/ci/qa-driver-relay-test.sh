#!/bin/bash
# Tests scripts/ci/qa-driver-relay.sh with a fake driver in a temp folder: it starts no window and
# needs no grant.
#   bash scripts/ci/qa-driver-relay-test.sh
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
relay="$here/qa-driver-relay.sh"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/qa-driver-relay-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
failures=0
check() { # name expected actual
  if [ "$2" = "$3" ]; then echo "ok [$1]"; else echo "FAIL [$1]: wanted '$2', got '$3'"; failures=$((failures + 1)); fi
}

# The fake driver prints its arguments, one per line, says something on stderr and exits 3; given
# "sleep" it sleeps past any timeout.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/symphony-qa-driver" <<'SH'
#!/bin/sh
[ "${1:-}" = sleep ] && exec sleep 30
printf '%s\n' "$@"
echo "said on stderr" >&2
exit 3
SH
chmod +x "$tmp/bin/symphony-qa-driver"
cp "$tmp/bin/symphony-qa-driver" "$tmp/bin/other-tool"

# A client as the window tests' QaDriver is one: one request line, one reply line.
cat > "$tmp/client.pl" <<'PERL'
use strict;
use warnings;
use IO::Socket::UNIX;
use JSON::PP;
use Socket qw(SOCK_STREAM);
my ($driver, $timeout, @arguments) = @ARGV;
my $socket = IO::Socket::UNIX->new(Type => SOCK_STREAM, Peer => $ENV{SYMPHONY_QA_DRIVER_RELAY}) or die "connect: $!\n";
my $json = JSON::PP->new->utf8->canonical;
print {$socket} $json->encode({ driver => $driver, arguments => \@arguments, timeout => $timeout + 0 }), "\n";
my $reply = $json->decode(scalar <$socket>);
print "$reply->{status}|$reply->{output}|$reply->{errors}";
PERL
# The wrapper names the socket for xcodebuild's test runner; the client reads it unprefixed.
client() { SYMPHONY_QA_DRIVER_RELAY="$TEST_RUNNER_SYMPHONY_QA_DRIVER_RELAY" perl "$tmp/client.pl" "$@"; }
export -f client
export tmp

reply=$(bash "$relay" bash -c 'client "$tmp/bin/symphony-qa-driver" 10 permissions "two words"')
check "runs the driver with its arguments and replies with its status, output and errors" \
  "3|permissions
two words
|said on stderr" "$reply"

reply=$(bash "$relay" bash -c 'client "$tmp/bin/other-tool" 10 permissions')
check "runs nothing but symphony-qa-driver" \
  "-1||qa-driver-relay: runs only symphony-qa-driver, not $tmp/bin/other-tool" "$reply"

reply=$(bash "$relay" bash -c 'client "$tmp/bin/symphony-qa-driver" 1 sleep')
check "kills a driver past its timeout" "-9||" "$reply"

bash "$relay" bash -c 'echo "$TEST_RUNNER_SYMPHONY_QA_DRIVER_RELAY" > "$tmp/socket"; exit 7'
check "exits with the command's status" 7 $?
socket=$(cat "$tmp/socket")
check "removes its socket's folder when the command exits" gone "$([ -e "$(dirname "$socket")" ] && echo there || echo gone)"

bash "$relay" > /dev/null 2>&1
check "needs a command" 2 $?

if [ "$failures" -gt 0 ]; then echo "$failures failure(s)"; exit 1; fi
echo "all passed"
