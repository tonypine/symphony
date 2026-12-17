#!/bin/bash
# Runs a CI step's command at the desktop of the Mac the job is on, alone there.
#
#   desktop-step.sh [--wait <minutes>] [--limit <minutes>] [--no-screen] [--env <NAME>]... -- <command...>
#
# On a VM whose GitHub jobs Symphony runs, each in an account of its own, `symphony-desktop-step` is on the job's
# PATH and the VM's agent runs the command, as the desktop's user, when its turn comes. The command then gets the
# variables named with --env and those below, and no other: a step's `env:` names each one it reads here too
# (scripts/ci/desktop-steps-test.py).
# On a VM whose runners share one login session, the command runs under scripts/ci/desktop-lock.sh, with the step's
# whole environment.
#
#   --no-screen   the command changes the login session and uses no screen (the keychain search list, say). In an
#                 account of the job's own nothing is shared, so it runs there at once, its secrets with it; the
#                 step's timeout-minutes is its limit.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
needs_screen=yes
times=()
names=()
while [ $# -gt 0 ] && [ "$1" != -- ]; do
  case "$1" in
    --no-screen) needs_screen=no; shift ;;
    --wait | --limit | --env)
      [ $# -ge 2 ] || { echo "desktop-step: $1 needs a value" >&2; exit 2; }
      if [ "$1" = --env ]; then names+=("$2"); else times+=("$1" "$2"); fi
      shift 2 ;;
    *) echo "desktop-step: unknown option $1" >&2; exit 2 ;;
  esac
done
[ $# -ge 2 ] || { echo "desktop-step: no command given" >&2; exit 2; }
shift

if ! command -v symphony-desktop-step > /dev/null 2>&1; then
  exec bash "$here/desktop-lock.sh" ${times[@]+"${times[@]}"} -- "$@"
fi
if [ "$needs_screen" = no ]; then exec "$@"; fi

# What GitHub gives every step, the tools the job set up in its own home, and git told that the checkout, another
# user's to the desktop's, is trusted.
export MIX_HOME="${MIX_HOME:-$HOME/.mix}" HEX_HOME="${HEX_HOME:-$HOME/.hex}"
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*'
options=()
for name in CI GITHUB_ACTIONS GITHUB_WORKSPACE GITHUB_OUTPUT GITHUB_ENV GITHUB_PATH GITHUB_STEP_SUMMARY RUNNER_TEMP \
  MIX_HOME HEX_HOME GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 ${names[@]+"${names[@]}"}; do
  options+=(--env "$name")
done
exec symphony-desktop-step ${times[@]+"${times[@]}"} "${options[@]}" -- "$@"
