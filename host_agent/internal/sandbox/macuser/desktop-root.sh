#!/bin/bash
# The Mac's own part of a desktop a test can use, run as root: by the agent for the desktop user it made
# (desktopready.go), and by scripts/qa/vm-hygiene.sh in a CI or QA VM. Safe to run again; a step that fails says so
# and the others still run. Argument: the user at the desktop.
#
#   - loginwindow never logs the auto-login user in behind the lock screen (autoLoginUserScreenLocked);
#   - that user's Notification Center never starts: a banner over a window takes the click meant for the app.
# On a VM only (kern.hv_vmm_present), what is the whole Mac's, which a person's Mac keeps as it is:
#   - the Mac never sleeps, its display neither;
#   - macOS installs no update by itself, and so never restarts for one in the middle of a job;
#   - Spotlight indexes nothing: its indexing takes the CPU a build and a test need;
#   - the clock is right: a VM's stops while its host sleeps, and a wrong clock fails TLS, tokens and signing.
set -u
user=${1:?usage: desktop-root.sh <user>}
uid=$(id -u "$user") || exit 1
failed=0
# step runs a command: one that fails is named with its exit status and what it said. With DESKTOP_STEPS set, each is
# named before it runs ("-- "), so a script stopped for taking too long says where.
step() {
  local said
  [ -z "${DESKTOP_STEPS:-}" ] || echo "-- $*"
  said=$("$@" 2>&1) || { echo "!! $*: exit $?: $said"; failed=1; }
}

loginwindow=${LOGINWINDOW_PREFERENCES:-/Library/Preferences/com.apple.loginwindow}
if defaults read "$loginwindow" autoLoginUserScreenLocked >/dev/null 2>&1; then
  step defaults delete "$loginwindow" autoLoginUserScreenLocked
fi
# The user's domain holds the setting before its first login as after (the gui domain is there only during a
# session); a session already running loses Notification Center now.
for label in com.apple.notificationcenterui com.apple.notificationcenterui.agent com.apple.usernoted; do
  step launchctl disable "user/$uid/$label"
  launchctl bootout "gui/$uid/$label" >/dev/null 2>&1 || true
done

if [ "$(sysctl -n kern.hv_vmm_present 2>/dev/null)" = 1 ]; then
  step pmset -a sleep 0 displaysleep 0 disksleep 0
  for key in AutomaticallyInstallMacOSUpdates AutomaticDownload AutomaticCheckEnabled; do
    step defaults write /Library/Preferences/com.apple.SoftwareUpdate "$key" -bool false
  done
  step defaults write /Library/Preferences/com.apple.commerce AutoUpdate -bool false
  step mdutil -a -i off
  step systemsetup -setusingnetworktime on
  # The network's word, not the Mac's: a time server that does not answer is said and fails nothing.
  kept=$failed
  # Perl's alarm, since sntp's own limit leaves out the name's lookup and macOS has no timeout(1).
  step perl -e 'alarm 10; exec @ARGV' sntp -t 5 -sS time.apple.com
  failed=$kept
fi
exit $failed
