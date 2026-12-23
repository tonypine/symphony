#!/bin/bash
# Runs a CI step's command at the desktop of the Mac VM the job is on, alone there: under scripts/ci/desktop-lock.sh,
# with the step's whole environment.
#
#   desktop-step.sh [--wait <minutes>] [--limit <minutes>] [--no-screen] [--env <NAME>]... -- <command...>
#
# A job VM's runners (one a slot) are one user, logged in at the VM's one desktop: they share its screen, keyboard,
# home folder and keychain search list, so a step that uses any of them takes the desktop lock, and waits its turn.
# --wait and --limit are the lock's.
#
#   --no-screen   the command uses no screen but changes the login session (the keychain search list, say). It takes
#                 the lock too: the session is the other slots' as well.
#   --env <NAME>  accepted, and means nothing: the command gets the step's whole environment. Workflows still pass it.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
times=()
screen=yes
while [ $# -gt 0 ] && [ "$1" != -- ]; do
  case "$1" in
    --no-screen) screen=no; shift ;;
    --wait | --limit | --env)
      [ $# -ge 2 ] || { echo "desktop-step: $1 needs a value" >&2; exit 2; }
      if [ "$1" != --env ]; then times+=("$1" "$2"); fi
      shift 2 ;;
    *) echo "desktop-step: unknown option $1" >&2; exit 2 ;;
  esac
done
[ $# -ge 2 ] || { echo "desktop-step: no command given" >&2; exit 2; }
shift

# What macOS still asks over the screen when the turn comes is an earlier step's, with nobody to answer it, and would
# cover this one's windows: ending the program that shows it takes it down, unanswered.
if [ "$screen" = yes ]; then
  set -- bash -c 'pkill -x -U "$(id -u)" UserNotificationCenter || true; exec "$@"' desktop-step "$@"
fi
exec bash "$here/desktop-lock.sh" ${times[@]+"${times[@]}"} -- "$@"
