#!/bin/bash
# The desktop user's part of a desktop a test can use, run as that user: by the agent for the desktop user it made
# (desktopready.go), before its first login as after, and by scripts/qa/vm-hygiene.sh in a CI or QA VM. Safe to run
# again; a step that fails says so and the others still run.
#
#   - Setup Assistant's first-login window ("MiniBuddy") never opens: loginwindow's MiniBuddyLaunch is false, the
#     user's and the Mac's (-currentHost, the one loginwindow reads), and its panes are marked seen for this macOS
#     version and build (a macOS update brings them back, so each run marks them again);
#   - the screen saver never starts and never asks for a password, so the lock screen never comes;
#   - no crash dialog, no window or app reopened at login, no app put to sleep in the background (App Nap);
#   - no notifications, no widgets or desktop icons, the Dock out of the way.
set -u
failed=0
# step runs a command: one that fails is named with its exit status and what it said. With DESKTOP_STEPS set, each is
# named before it runs ("-- "), so a script stopped for taking too long says where.
step() {
  local said
  [ -z "${DESKTOP_STEPS:-}" ] || echo "-- $*"
  said=$("$@" 2>&1) || { echo "!! $*: exit $?: $said"; failed=1; }
}

step defaults -currentHost write com.apple.loginwindow MiniBuddyLaunch -bool false
step defaults write com.apple.loginwindow MiniBuddyLaunch -bool false
step defaults write com.apple.loginwindow MiniBuddyLaunchReason -int 0
for pane in Accessibility ActivationLock AppStore ApplePaySetup AppearanceSetup CloudSetup LockdownMode Privacy \
  ScreenTime SiriSetup SyncSetup SyncSetup2 TermsOfAddress TouchIDSetup iCloudLoginForStorageServices; do
  step defaults write com.apple.SetupAssistant "DidSee$pane" -bool true
done
version=$(sw_vers -productVersion 2>/dev/null)
build=$(sw_vers -buildVersion 2>/dev/null)
if [ -n "$version" ]; then
  for key in LastSeenAgeRangeSelectionProductVersion LastSeenCloudProductVersion LastSeenDiagnosticsProductVersion \
    LastSeenSiriProductVersion LastPreLoginTasksPerformedVersion InitialSetupProductVersion; do
    step defaults write com.apple.SetupAssistant "$key" -string "$version"
  done
fi
if [ -n "$build" ]; then
  for key in LastPreLoginTasksPerformedBuild LastSeenBuddyBuildVersion InitialSetupBuildVersion; do
    step defaults write com.apple.SetupAssistant "$key" -string "$build"
  done
fi

step defaults -currentHost write com.apple.screensaver idleTime -int 0
step defaults write com.apple.screensaver askForPassword -int 0
step defaults write com.apple.CrashReporter DialogType -string none
step defaults write com.apple.loginwindow TALLogoutSavesState -bool false
step defaults write com.apple.loginwindow LoginwindowLaunchesRelaunchApps -bool false
step defaults write -g NSQuitAlwaysKeepsWindows -bool false
step defaults write -g NSAppSleepDisabled -bool true

step defaults write com.apple.WindowManager StandardHideWidgets -int 1
step defaults write com.apple.WindowManager StageManagerHideWidgets -int 1
step defaults write com.apple.WindowManager StandardHideDesktopIcons -int 1
step defaults write com.apple.finder CreateDesktop -bool false
step defaults write com.apple.dock autohide -bool true
step defaults write com.apple.dock autohide-delay -float 1000
step defaults write com.apple.dock show-recents -bool false
step defaults write com.apple.dock launchanim -bool false
exit $failed
