#!/bin/sh
# Fails, naming each one, when anything of a Mac host sandbox is left on this machine: a sandbox user
# (symphony-run-*) or its group, its home, its private temp folder (/private/tmp/sy/*), its Seatbelt profiles and
# control folder (/var/run/symphony), its state folder (/var/db/symphony-agent/sandboxes), its UI
# sessions' evidence (/var/db/symphony-ui-evidence/<ticket>), a file in
# /private/tmp of a user that no longer exists (Claude Code's /tmp/claude-<uid> among them), an
# egress proxy listener on the agent's ports (47200-47455), a running symphony-agent (but the one that reads the
# VM's usage for its Mac), or what its
# provision-operator made for a person's SSH sessions: the user symphony-operator, its home, its
# sudoers file and its part of sshd's configuration, or the record of a Remote Login it did not put
# back (macos-host-remote-login.sh), which is put back here at once, with --remove or without.
# /var/db/symphony-desktop-grants.json is not one: it is the host's provisioning record of the grants
# its desktop sessions hold (scripts/qa-vm/provision.sh), kept between jobs.
#
# The macos-e2e job runs it before it starts (a job VM lives until no job waits: what a killed job left is
# removed and named, and what stays fails this one rather than hide in it) and after its teardown.
#
#   scripts/ci/macos-host-leftovers.sh
#   scripts/ci/macos-host-leftovers.sh --remove
#
# --remove removes what it finds, as the agent removes a sandbox (sysadminctl -deleteUser, the
# user's group, its folders), and still fails naming each one: the job that left them stays red,
# and the next one starts on a clean machine.
#
# Paths are macuser.New's (host_agent/internal/sandbox/macuser/macuser.go); the overrides are for
# this script's own test.
set -u

home_root="${LEFTOVERS_HOME_ROOT:-/Users}"
temp_root="${LEFTOVERS_TEMP_ROOT:-/private/tmp/sy}"
control_root="${LEFTOVERS_CONTROL_ROOT:-/var/run/symphony}"
state_root="${LEFTOVERS_STATE_ROOT:-/var/db/symphony-agent/sandboxes}"
evidence_root="${LEFTOVERS_EVIDENCE_ROOT:-/var/db/symphony-ui-evidence}"
tmp_root="${LEFTOVERS_TMP_ROOT:-/private/tmp}"
sudoers_root="${LEFTOVERS_SUDOERS_ROOT:-/etc/sudoers.d}"
sshd_root="${LEFTOVERS_SSHD_ROOT:-/etc/ssh/sshd_config.d}"
list_users="${LEFTOVERS_LIST_USERS:-dscl . -list /Users}"
list_groups="${LEFTOVERS_LIST_GROUPS:-dscl . -list /Groups}"
list_listeners="${LEFTOVERS_LIST_LISTENERS:-lsof -nP -iTCP:47200-47455 -sTCP:LISTEN}"
list_agents="${LEFTOVERS_LIST_AGENTS:-pgrep -fl /opt/symphony/symphony-agent}"

remove=0
[ "${1:-}" = "--remove" ] && remove=1
# The commands --remove runs; the overrides are for this script's own test.
delete_user="${LEFTOVERS_DELETE_USER:-sudo -n /usr/sbin/sysadminctl -deleteUser}"
delete_group="${LEFTOVERS_DELETE_GROUP:-sudo -n /usr/bin/dscl . -delete}"
remove_path="${LEFTOVERS_REMOVE_PATH:-sudo -n rm -rf}"
stop_agents="${LEFTOVERS_STOP_AGENTS:-sudo -n kill}"
# Lists the folders only root lists (the agent makes the state folder's parent 0700 and the
# evidence root 0711); the override is for this script's own test.
as_root="${LEFTOVERS_AS_ROOT-sudo -n}"
remote_login_record="${LEFTOVERS_REMOTE_LOGIN_RECORD:-/var/db/symphony-ci/remote-login}"
restore_remote_login="${LEFTOVERS_RESTORE_REMOTE_LOGIN:-$(dirname "$0")/macos-host-remote-login.sh restore}"

found=0
leftover() {
  echo "leftover: $*" >&2
  found=1
}

# The agent first, so it makes nothing new while the rest goes. The program that reads this VM's usage for the Mac it
# is on (`symphony-agent read-usage`, which the Mac's agent keeps running in each of its VMs) is the machine's own, and
# no sandbox's: it is neither a leftover nor stopped.
agents="$($list_agents 2>/dev/null | grep -v ' read-usage$')"
if [ -n "$agents" ]; then
  leftover "a running host agent: $agents"
  # shellcheck disable=SC2046 # one argument for each process
  [ "$remove" -eq 1 ] && { $stop_agents $(printf '%s\n' "$agents" | awk '{print $1}') >/dev/null 2>&1; sleep 2; }
fi
# Before its user goes: the SSH access group lists the operator by ID too, and only its user tells which.
if [ -e "$remote_login_record" ]; then
  if restored="$($restore_remote_login 2>&1)"; then
    leftover "Remote Login as an earlier job left it; now $restored"
  else
    leftover "Remote Login as an earlier job left it, and it could not be restored: $restored"
  fi
fi
for user in $($list_users 2>/dev/null | grep '^symphony-run-'); do
  leftover "sandbox user $user"
  if [ "$remove" -eq 1 ]; then
    $delete_user "$user" >/dev/null 2>&1
    $delete_group "/Groups/$user" >/dev/null 2>&1
  fi
done
# After the users: --remove took each one's group with it.
for group in $($list_groups 2>/dev/null | grep '^symphony-run-'); do
  leftover "sandbox group $group"
  [ "$remove" -eq 1 ] && $delete_group "/Groups/$group" >/dev/null 2>&1
done
if $list_users 2>/dev/null | grep -qx 'symphony-operator'; then
  leftover "operator user symphony-operator"
  [ "$remove" -eq 1 ] && $delete_user symphony-operator >/dev/null 2>&1
fi
for home in "$home_root"/symphony-run-* "$home_root/symphony-operator"; do
  [ -e "$home" ] || continue
  leftover "sandbox home $home"
  [ "$remove" -eq 1 ] && $remove_path "$home"
done
for path in "$temp_root"/* "$control_root"/*; do
  [ -e "$path" ] || continue
  leftover "sandbox path $path"
  [ "$remove" -eq 1 ] && $remove_path "$path"
done
# Names each of the paths (one per line) as a leftover, and removes it under --remove. The paths are
# listed in full first, so a removal never cuts the listing short.
report_paths() {
  label="$1"
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    leftover "$label $path"
    [ "$remove" -eq 1 ] && $remove_path "$path"
  done <<PATHS
$2
PATHS
}

if ! $as_root true 2>/dev/null; then
  leftover "cannot run as root ($as_root): $state_root, $evidence_root and $tmp_root are unchecked"
else
  # The way to root first. The sudoers folder is one only root may list.
  for path in "$sudoers_root/symphony-operator" "$sshd_root/010-symphony-operator.conf"; do
    $as_root test -e "$path" || continue
    leftover "operator file $path"
    [ "$remove" -eq 1 ] && $remove_path "$path"
  done
  for root in "$state_root" "$evidence_root"; do
    $as_root test -e "$root" || continue
    if paths="$($as_root find "$root" -mindepth 1 -maxdepth 1 2>&1)"; then
      report_paths "sandbox path" "$paths"
    else
      leftover "cannot list $root: $paths"
    fi
  done
  if [ -d "$tmp_root" ]; then
    # A file whose owner no longer exists was a sandbox user's: Claude Code's /tmp/claude-<uid>, or
    # anything a run wrote outside its own temp folder. A file that goes while find walks is no
    # failure: only what it lists counts.
    report_paths "a deleted user's file" "$($as_root find "$tmp_root" -xdev -nouser -maxdepth 3 2>/dev/null)"
  fi
fi
listeners="$($list_listeners 2>/dev/null | tail -n +2)"
[ -n "$listeners" ] && leftover "egress proxy listener(s): $listeners"

if [ "$found" -ne 0 ]; then
  if [ "$remove" -eq 1 ]; then
    echo "macos-host-leftovers: removed what a Mac host sandbox left; see above." >&2
  else
    echo "macos-host-leftovers: this machine holds what a Mac host sandbox left; see above." >&2
  fi
  exit 1
fi
echo "macos-host-leftovers: nothing of a sandbox is left."
