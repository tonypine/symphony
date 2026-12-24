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
  mkdir -p "$scratch/root/Users" "$scratch/root/sy" "$scratch/root/run" "$scratch/root/state" "$scratch/root/evidence" "$scratch/root/tmp"
  export LEFTOVERS_HOME_ROOT="$scratch/root/Users" LEFTOVERS_TEMP_ROOT="$scratch/root/sy"
  export LEFTOVERS_CONTROL_ROOT="$scratch/root/run" LEFTOVERS_STATE_ROOT="$scratch/root/state"
  export LEFTOVERS_EVIDENCE_ROOT="$scratch/root/evidence" LEFTOVERS_AS_ROOT=""
  export LEFTOVERS_TMP_ROOT="$scratch/root/none"
  export LEFTOVERS_LIST_USERS="printf admin\n" LEFTOVERS_LIST_GROUPS="printf staff\n" LEFTOVERS_LIST_LISTENERS="true" LEFTOVERS_LIST_AGENTS="true"
  export LEFTOVERS_REMOVE_PATH="rm -rf" LEFTOVERS_DELETE_USER="echo deleted-user" LEFTOVERS_DELETE_GROUP="true"
  export LEFTOVERS_STOP_AGENTS="true" LEFTOVERS_REMOTE_LOGIN_RECORD="$scratch/root/remote-login"
  export LEFTOVERS_RESTORE_REMOTE_LOGIN="echo restored: Remote Login off"
  mkdir -p "$scratch/root/sudoers.d" "$scratch/root/sshd_config.d"
  export LEFTOVERS_SUDOERS_ROOT="$scratch/root/sudoers.d" LEFTOVERS_SSHD_ROOT="$scratch/root/sshd_config.d"
}

expect() {
  name="$1" status="$2" needle="$3"; shift 3
  output="$(sh "$script" "$@" 2>&1)"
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
export LEFTOVERS_LIST_GROUPS="printf staff\nsymphony-run-SY-1\n"
expect "a sandbox group with no user fails" 1 "sandbox group symphony-run-SY-1"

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
mkdir "$scratch/root/state/SY-1"
expect "a state folder fails" 1 "state/SY-1"

setup
mkdir "$scratch/root/evidence/SY-1"
expect "a ticket's UI evidence fails" 1 "evidence/SY-1"

setup
export LEFTOVERS_LIST_USERS="printf admin\nsymphony-operator\n"
expect "the operator user fails" 1 "operator user symphony-operator"

setup
touch "$scratch/root/sudoers.d/symphony-operator"
expect "the operator's sudoers file fails" 1 "operator file .*sudoers.d/symphony-operator"

setup
touch "$scratch/root/sshd_config.d/010-symphony-operator.conf"
expect "the operator's sshd file fails" 1 "operator file .*010-symphony-operator.conf"

setup
echo off >"$scratch/root/remote-login"
expect "a killed job's Remote Login is restored and reported" 1 "now restored: Remote Login off"

setup
echo off >"$scratch/root/remote-login"
export LEFTOVERS_RESTORE_REMOTE_LOGIN="ls $scratch/none"
expect "one that could not be restored says why" 1 "could not be restored: .*No such file"

setup
export LEFTOVERS_AS_ROOT="false"
expect "a refused sudo is a failure, not a clean machine" 1 "cannot run as root"

setup
export LEFTOVERS_LIST_LISTENERS="printf COMMAND\nsymphony 1 root TCP 127.0.0.1:47200\n"
expect "a proxy listener fails" 1 "egress proxy listener"

setup
export LEFTOVERS_LIST_AGENTS="echo 42 /opt/symphony/symphony-agent"
expect "a running agent fails" 1 "a running host agent"

setup
export LEFTOVERS_LIST_AGENTS="printf 575\040/usr/bin/sudo\040-n\040/opt/symphony/symphony-agent\040read-usage\n577\040/opt/symphony/symphony-agent\040read-usage\n"
expect "the VM's usage reader is no leftover" 0 "nothing of a sandbox is left"

setup
export LEFTOVERS_LIST_AGENTS="printf 577\040/opt/symphony/symphony-agent\040read-usage\n42\040/opt/symphony/symphony-agent\040run\n"
printf 'echo "$@" > "%s"\n' "$scratch/stopped" > "$scratch/stop.sh"
export LEFTOVERS_STOP_AGENTS="sh $scratch/stop.sh"
expect "--remove stops the agent and leaves the usage reader" 1 "a running host agent: 42 /opt/symphony/symphony-agent run" --remove
if [ "$(cat "$scratch/stopped" 2>/dev/null)" != "42" ]; then
  echo "FAIL --remove stopped: $(cat "$scratch/stopped" 2>/dev/null)"
  failures=$((failures + 1))
else
  echo "ok   --remove stops only the agent"
fi

setup
mkdir -p "$scratch/root/Users/symphony-run-SY-1" "$scratch/root/sy/1a2b3c4d" "$scratch/root/evidence/SY-1/pass" \
  "$scratch/root/evidence/SY-2" "$scratch/root/evidence/SY-3" "$scratch/root/evidence/SY-4"
mkdir "$scratch/root/Users/symphony-operator"
touch "$scratch/root/run/SY-1.sb" "$scratch/root/sudoers.d/symphony-operator" "$scratch/root/sshd_config.d/010-symphony-operator.conf"
expect "--remove names what it removes and fails" 1 "removed what a Mac host sandbox left" --remove
if [ -e "$scratch/root/Users/symphony-run-SY-1" ] || [ -e "$scratch/root/sy/1a2b3c4d" ] || [ -e "$scratch/root/run/SY-1.sb" ] || [ -n "$(ls "$scratch/root/evidence")" ]; then
  echo "FAIL --remove left a sandbox folder"
  failures=$((failures + 1))
else
  echo "ok   --remove removes the sandbox folders"
fi
expect "after --remove the machine is clean" 0 "nothing of a sandbox is left"

[ "$failures" -eq 0 ] || exit 1
