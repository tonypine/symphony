#!/bin/sh
# What the macos-host-e2e job found of this Mac's Remote Login, kept so it can always be put back:
# ci-macos persists between jobs, and a killed job runs no teardown. The record is root's and outlives
# the job (RUNNER_TEMP does not).
#
#   scripts/ci/macos-host-remote-login.sh record    before Remote Login or com.apple.access_ssh changes
#   scripts/ci/macos-host-remote-login.sh restore   symphony-operator out of com.apple.access_ssh, and
#                                                   Remote Login off again where it was found off
#
# restore without a record does nothing and prints nothing; with one it prints what it put back, and
# removes the record only once both are checked. record never replaces a record: that one is of the
# state before an earlier job, still to be put back. The overrides are for this script's own test.
set -eu

record_file="${REMOTE_LOGIN_RECORD:-/var/db/symphony-ci/remote-login}"
as_root="${REMOTE_LOGIN_AS_ROOT-sudo -n}"
launchctl="${REMOTE_LOGIN_LAUNCHCTL:-/bin/launchctl}"
dscl="${REMOTE_LOGIN_DSCL:-/usr/bin/dscl}"
dseditgroup="${REMOTE_LOGIN_DSEDITGROUP:-/usr/sbin/dseditgroup}"
service=system/com.openssh.sshd
group=com.apple.access_ssh
operator=symphony-operator

fail() { echo "macos-host-remote-login: $*" >&2; exit 1; }

# launchctl answers 113 for a service that is not loaded; any other failure says nothing of it.
is_on() {
  status=0
  answer="$($as_root "$launchctl" print "$service" 2>&1)" || status=$?
  case "$status" in
    0) return 0 ;;
    113) return 1 ;;
    *) fail "launchctl print $service failed with status $status: $answer" ;;
  esac
}

# A group keeps its members twice: by name (GroupMembership) and by the user's ID (GroupMembers).
# dscl answers 0 and "No such key" for a group with none in a list, 56 for no such group or user.
lists() {
  status=0
  answer="$("$dscl" . -read "/Groups/$group" "$1" 2>&1)" || status=$?
  case "$status" in
    0) printf '%s\n' "$answer" | tr ' ' '\n' | grep -qxF "$2" ;;
    56) return 1 ;;
    *) fail "reading $1 of $group failed with status $status: $answer" ;;
  esac
}

# Sets operator_id, empty once the user is deleted.
read_operator_id() {
  status=0
  answer="$("$dscl" . -read "/Users/$operator" GeneratedUID 2>&1)" || status=$?
  case "$status" in
    0) operator_id="$(printf '%s\n' "$answer" | sed -n 's/^\(dsAttrTypeStandard:\)\{0,1\}GeneratedUID: *//p')"
       [ -n "$operator_id" ] || fail "dscl answered no GeneratedUID for $operator: $answer" ;;
    56) operator_id="" ;;
    *) fail "reading the ID of $operator failed with status $status: $answer" ;;
  esac
}

is_listed_by_name() { lists GroupMembership "$operator"; }
is_listed_by_id() { [ -n "$operator_id" ] && lists GroupMembers "$operator_id"; }
is_operator_member() { is_listed_by_name || is_listed_by_id; }

# dseditgroup takes a user out of both lists, and needs the user. dscl takes out what is left: the
# name of a user already deleted, or all of it when dseditgroup fails.
remove_operator() {
  if [ -n "$operator_id" ]; then
    status=0
    answer="$($as_root "$dseditgroup" -o edit -d "$operator" -t user "$group" 2>&1)" || status=$?
    [ "$status" -eq 0 ] || echo "macos-host-remote-login: dseditgroup failed with status $status, so dscl removes $operator: $answer" >&2
  else
    echo "macos-host-remote-login: $operator is already deleted, so whether $group still lists its ID is unknown" >&2
  fi
  if is_listed_by_name; then $as_root "$dscl" . -delete "/Groups/$group" GroupMembership "$operator"; fi
  if is_listed_by_id; then $as_root "$dscl" . -delete "/Groups/$group" GroupMembers "$operator_id"; fi
}

case "${1:-}" in
  record)
    [ ! -e "$record_file" ] || fail "$record_file is there: an earlier job's Remote Login is still to be restored"
    if is_on; then found=on; else found=off; fi
    $as_root mkdir -p "$(dirname "$record_file")"
    # Whole or not at all: the job may be killed here too.
    printf '%s\n' "$found" | $as_root tee "$record_file.new" >/dev/null
    $as_root mv -f "$record_file.new" "$record_file"
    ;;
  restore)
    [ -e "$record_file" ] || exit 0
    found="$($as_root cat "$record_file")"
    case "$found" in on | off) ;; *) fail "$record_file holds \"$found\", not on or off" ;; esac
    read_operator_id
    if is_operator_member; then
      remove_operator
      is_listed_by_name && fail "$operator is still in $group by name"
      is_listed_by_id && fail "$operator is still in $group by ID"
      echo "restored: $operator out of $group"
    fi
    if [ "$found" = off ]; then
      if is_on; then $as_root "$launchctl" bootout "$service"; fi
      $as_root "$launchctl" disable "$service"
      tries=0
      while is_on; do
        tries=$((tries + 1))
        [ "$tries" -lt 10 ] || fail "Remote Login is still on after launchctl bootout $service"
        sleep 1
      done
    fi
    $as_root rm -f "$record_file"
    echo "restored: Remote Login $found, as the job found it"
    ;;
  *)
    echo "usage: scripts/ci/macos-host-remote-login.sh record|restore" >&2
    exit 2
    ;;
esac
