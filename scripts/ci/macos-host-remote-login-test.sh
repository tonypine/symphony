#!/bin/sh
# Tests scripts/ci/macos-host-remote-login.sh on a scratch record and stand-in tools that answer as
# macOS's do:
#   sh scripts/ci/macos-host-remote-login-test.sh
set -u

script="$(cd "$(dirname "$0")" && pwd)/macos-host-remote-login.sh"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/remote-login-test.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
failures=0
record="$scratch/db/remote-login"

cat >"$scratch/launchctl" <<'TOOL'
#!/bin/sh
state="$(dirname "$0")"
echo "$*" >>"$state/calls"
case "$1" in
  print)
    [ -f "$state/broken" ] && { echo "Operation not permitted" >&2; exit 1; }
    [ -f "$state/on" ] && { printf 'system/com.openssh.sshd = {\n}\n'; exit 0; }
    printf 'Bad request.\nCould not find service "com.openssh.sshd" in domain for system\n' >&2
    exit 113 ;;
  bootout) rm "$state/on" ;;
esac
TOOL
cat >"$scratch/dscl" <<'TOOL'
#!/bin/sh
state="$(dirname "$0")"
case "$2" in
  -read) if [ -f "$state/member" ]; then echo "GroupMembership: tonypine symphony-operator"; else echo "No such key: GroupMembership"; fi ;;
  -delete) [ "$5" = symphony-operator ] && rm "$state/member" ;;
esac
TOOL
chmod +x "$scratch/launchctl" "$scratch/dscl"
export REMOTE_LOGIN_RECORD="$record" REMOTE_LOGIN_AS_ROOT="" REMOTE_LOGIN_LAUNCHCTL="$scratch/launchctl" REMOTE_LOGIN_DSCL="$scratch/dscl"

setup() { rm -rf "$scratch/db" "$scratch/on" "$scratch/member" "$scratch/broken" "$scratch/calls"; }

# expect <name> <status> <output, whole line or ""> <command>
expect() {
  output="$(sh "$script" "$4" 2>&1)"
  actual=$?
  if [ "$actual" -ne "$2" ] || { [ -n "$3" ] && ! printf '%s\n' "$output" | grep -qF "$3"; } || { [ -z "$3" ] && [ -n "$output" ]; }; then
    echo "FAIL $1: status $actual, output: $output"
    failures=$((failures + 1))
  else
    echo "ok   $1"
  fi
}

holds() {
  name="$1"; shift
  if "$@"; then echo "ok   $name"; else echo "FAIL $name"; failures=$((failures + 1)); fi
}

setup
expect "with no record there is nothing to restore" 0 "" restore
holds "and nothing was run" test ! -e "$scratch/calls"

setup
expect "Remote Login found off is recorded" 0 "" record
holds "as off" grep -qx off "$record"
# The job turns it on, lets the operator in, and is killed.
touch "$scratch/on" "$scratch/member"
expect "the next job does not record over it" 1 "still to be restored" record
expect "the next job puts Remote Login back off" 0 "restored: Remote Login off" restore
holds "it is off" test ! -e "$scratch/on"
holds "and stays off at the next boot" grep -qx "disable system/com.openssh.sshd" "$scratch/calls"
holds "the operator is out of the access group" test ! -e "$scratch/member"
holds "the record is gone" test ! -e "$record"

setup
touch "$scratch/on"
expect "Remote Login found on is recorded" 0 "" record
touch "$scratch/member"
expect "and stays on, without the operator" 0 "restored: symphony-operator out of com.apple.access_ssh" restore
holds "it is on" test -e "$scratch/on"
holds "the operator is out" test ! -e "$scratch/member"

setup
touch "$scratch/broken"
expect "a launchctl that cannot say is no record" 1 "Operation not permitted" record
holds "nothing was recorded" test ! -e "$record"

setup
mkdir "$scratch/db"
echo maybe >"$record"
expect "a record that says neither is named" 1 "not on or off" restore
holds "and kept" test -e "$record"

[ "$failures" -eq 0 ] || exit 1
