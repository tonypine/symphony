#!/bin/sh
# Tests scripts/ci/macos-host-leftovers.sh on scratch folders and stand-in commands:
#   sh scripts/ci/macos-host-leftovers-test.sh
set -u

script="$(cd "$(dirname "$0")" && pwd)/macos-host-leftovers.sh"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/leftovers-test.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
failures=0

setup() {
  rm -rf "$scratch/root"
  mkdir -p "$scratch/root/Users" "$scratch/root/sy" "$scratch/root/run" "$scratch/root/state" "$scratch/root/tmp"
  export LEFTOVERS_HOME_ROOT="$scratch/root/Users" LEFTOVERS_TEMP_ROOT="$scratch/root/sy"
  export LEFTOVERS_CONTROL_ROOT="$scratch/root/run" LEFTOVERS_STATE_ROOT="$scratch/root/state"
  export LEFTOVERS_GRANTS_FILE="$scratch/root/grants.json" LEFTOVERS_TMP_ROOT="$scratch/root/none"
  export LEFTOVERS_LIST_USERS="printf admin\n" LEFTOVERS_LIST_LISTENERS="true" LEFTOVERS_LIST_AGENTS="true"
}

expect() {
  name="$1" status="$2" needle="$3"
  output="$(sh "$script" 2>&1)"
  actual=$?
  if [ "$actual" -ne "$status" ] || ! printf '%s' "$output" | grep -q "$needle"; then
    echo "FAIL $name: status $actual, output: $output"
    failures=$((failures + 1))
  else
    echo "ok   $name"
  fi
}

setup
expect "a clean machine passes" 0 "nothing of a sandbox is left"

setup
export LEFTOVERS_LIST_USERS="printf admin\nsymphony-run-SY-1\n"
expect "a sandbox user fails" 1 "sandbox user symphony-run-SY-1"

setup
mkdir "$scratch/root/Users/symphony-run-SY-1"
expect "a sandbox home fails" 1 "sandbox home"

setup
touch "$scratch/root/run/SY-1.sb"
expect "a profile fails" 1 "SY-1.sb"

setup
mkdir "$scratch/root/sy/1a2b3c4d"
expect "a temp folder fails" 1 "1a2b3c4d"

setup
echo '[{"client":"x"}]' >"$scratch/root/grants.json"
expect "a TCC grant left fails" 1 "TCC grants"

setup
echo '[]' >"$scratch/root/grants.json"
expect "an empty grants list passes" 0 "nothing of a sandbox is left"

setup
export LEFTOVERS_LIST_LISTENERS="printf COMMAND\nsymphony 1 root TCP 127.0.0.1:47200\n"
expect "a proxy listener fails" 1 "egress proxy listener"

setup
export LEFTOVERS_LIST_AGENTS="echo 42 /opt/symphony/symphony-agent"
expect "a running agent fails" 1 "a running host agent"

[ "$failures" -eq 0 ] || exit 1
