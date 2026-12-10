#!/bin/sh
# Fails, naming each one, when anything of a Mac host sandbox is left on this machine: a sandbox user
# (symphony-run-*), its home, its private temp folder (/private/tmp/sy/*), its Seatbelt profiles and
# control folder (/var/run/symphony), its state folder (/var/db/symphony-agent/sandboxes), a file in
# /private/tmp of a user that no longer exists (Claude Code's /tmp/claude-<uid> among them), an
# egress proxy listener on the agent's ports (47200-47455), a TCC grant the agent still lists
# (grants.json), or a running symphony-agent.
#
# The macos-host-e2e job runs it before it starts (ci-macos persists between jobs: a leftover of an
# earlier job fails this one loudly rather than hide in it) and after its teardown.
#
#   scripts/ci/macos-host-leftovers.sh
#
# Paths are macuser.New's (host_agent/internal/sandbox/macuser/macuser.go); the overrides are for
# this script's own test.
set -u

home_root="${LEFTOVERS_HOME_ROOT:-/Users}"
temp_root="${LEFTOVERS_TEMP_ROOT:-/private/tmp/sy}"
control_root="${LEFTOVERS_CONTROL_ROOT:-/var/run/symphony}"
state_root="${LEFTOVERS_STATE_ROOT:-/var/db/symphony-agent/sandboxes}"
grants_file="${LEFTOVERS_GRANTS_FILE:-/var/db/symphony-agent/grants.json}"
tmp_root="${LEFTOVERS_TMP_ROOT:-/private/tmp}"
list_users="${LEFTOVERS_LIST_USERS:-dscl . -list /Users}"
list_listeners="${LEFTOVERS_LIST_LISTENERS:-lsof -nP -iTCP:47200-47455 -sTCP:LISTEN}"
list_agents="${LEFTOVERS_LIST_AGENTS:-pgrep -fl /opt/symphony/symphony-agent}"

found=0
leftover() {
  echo "leftover: $*" >&2
  found=1
}

for user in $($list_users 2>/dev/null | grep '^symphony-run-'); do
  leftover "sandbox user $user"
done
for home in "$home_root"/symphony-run-*; do
  [ -e "$home" ] && leftover "sandbox home $home"
done
for path in "$temp_root"/* "$control_root"/* "$state_root"/*; do
  [ -e "$path" ] && leftover "sandbox path $path"
done
if [ -d "$tmp_root" ]; then
  # A file whose owner no longer exists was a sandbox user's: Claude Code's /tmp/claude-<uid>, or
  # anything a run wrote outside its own temp folder.
  sudo -n find "$tmp_root" -xdev -nouser -maxdepth 3 2>/dev/null | while read -r path; do
    echo "leftover: a deleted user's file $path" >&2
    echo found
  done | grep -q found && found=1
fi
if [ -s "$grants_file" ] && [ "$(tr -d ' \n' <"$grants_file")" != "[]" ] && [ "$(tr -d ' \n' <"$grants_file")" != "{}" ]; then
  leftover "TCC grants the agent still lists in $grants_file: $(cat "$grants_file")"
fi
listeners="$($list_listeners 2>/dev/null | tail -n +2)"
[ -n "$listeners" ] && leftover "egress proxy listener(s): $listeners"
agents="$($list_agents 2>/dev/null)"
[ -n "$agents" ] && leftover "a running host agent: $agents"

if [ "$found" -ne 0 ]; then
  echo "macos-host-leftovers: this machine holds what a Mac host sandbox left; see above." >&2
  exit 1
fi
echo "macos-host-leftovers: nothing of a sandbox is left."
