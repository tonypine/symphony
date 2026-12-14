//go:build !windows

package macuser

import (
	"context"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// A desktop job needs a desktop a test can use: the desktop user's session open, unlocked, with no
// first-login window over it. A user the agent made gets that at every agent start (readyDesktop),
// before its first login as after: macOS keeps its own defaults otherwise, and they are not that.
//
//   - loginwindow's autoLoginUserScreenLocked (root's, in LoginWindowPreferences) logs the
//     auto-login user in behind the lock screen, which no test gets past: it is removed.
//   - Setup Assistant's first-login window ("MiniBuddy") opens over the session at its first login
//     and again after a macOS update: loginwindow's MiniBuddyLaunch, the user's and the Mac's
//     (-currentHost, which is the one loginwindow reads), is false, and Setup Assistant's panes are
//     marked seen for the macOS version and build of the host.
//   - The screen saver, which the lock screen follows, never starts (idleTime 0).
//   - No crash dialog, no windows restored at login, and no macOS update installed by itself (and
//     its restart) in the middle of a job.
//
// The user's settings are written as the user, in its session when it is logged in (launchctl
// asuser), so that macOS's preferences daemon, which holds them, is the one that writes them.
//
// A user the agent was told to use as it is, or one it did not make, is never changed; a desktop
// job is still refused while its session is locked (desktopLocked).

// setupAssistantPanes are Setup Assistant's first-login panes, marked seen.
var setupAssistantPanes = []string{
	"DidSeeAccessibility", "DidSeeActivationLock", "DidSeeAppStore", "DidSeeApplePaySetup",
	"DidSeeAppearanceSetup", "DidSeeCloudSetup", "DidSeeLockdownMode", "DidSeePrivacy",
	"DidSeeScreenTime", "DidSeeSiriSetup", "DidSeeSyncSetup", "DidSeeSyncSetup2",
	"DidSeeTermsOfAddress", "DidSeeTouchIDSetup", "DidSeeiCloudLoginForStorageServices",
}

// setupAssistantVersions are the macOS versions Setup Assistant last ran its panes for.
var setupAssistantVersions = []string{
	"LastSeenAgeRangeSelectionProductVersion", "LastSeenCloudProductVersion",
	"LastSeenDiagnosticsProductVersion", "LastSeenSiriProductVersion",
	"LastPreLoginTasksPerformedVersion", "InitialSetupProductVersion",
}

// setupAssistantBuilds are the macOS builds Setup Assistant last ran for.
var setupAssistantBuilds = []string{
	"LastPreLoginTasksPerformedBuild", "LastSeenBuddyBuildVersion", "InitialSetupBuildVersion",
}

// softwareUpdatePreferences are macOS's own update settings, root's.
const softwareUpdatePreferences = "/Library/Preferences/com.apple.SoftwareUpdate"

// lockedAtLogin is loginwindow's key that logs the auto-login user in behind the lock screen.
const lockedAtLogin = "autoLoginUserScreenLocked"

// readyTimeout bounds readyDesktop, which runs under the desktop user's lock.
const readyTimeout = time.Minute

// readyDesktop gives the desktop user, one the agent made, a desktop a test can use, as the comment
// above says. Only the lock at login stops it (and so the agent's start or a sandbox): a setting
// that could not be written is logged, and the desktop is still checked before each job.
func (d *Driver) readyDesktop(ctx context.Context, user account) error {
	ctx, cancel := context.WithTimeout(ctx, readyTimeout)
	defer cancel()
	if _, err := d.run(ctx, d.Tools.Defaults, "read", d.LoginWindowPreferences, lockedAtLogin); err == nil {
		if _, err := d.run(ctx, d.Tools.Defaults, "delete", d.LoginWindowPreferences, lockedAtLogin); err != nil {
			return err
		}
	}
	// macOS installs its own updates, and restarts for them, with no regard for a job: never, on a
	// VM. A person's Mac keeps its own.
	if d.inVM() {
		for _, key := range []string{"AutomaticallyInstallMacOSUpdates", "AutomaticDownload"} {
			if _, err := d.run(ctx, d.Tools.Defaults, "write", softwareUpdatePreferences, key, "-bool", "false"); err != nil {
				d.Log.Printf("the desktop: macOS's %s could not be turned off: %v", key, err)
			}
		}
	}
	writes := [][]string{
		{"-currentHost", "write", "com.apple.loginwindow", "MiniBuddyLaunch", "-bool", "false"},
		{"write", "com.apple.loginwindow", "MiniBuddyLaunch", "-bool", "false"},
		{"write", "com.apple.loginwindow", "MiniBuddyLaunchReason", "-int", "0"},
		{"-currentHost", "write", "com.apple.screensaver", "idleTime", "-int", "0"},
		// A crash's dialog, and the windows a session restores at login, would cover the app.
		{"write", "com.apple.CrashReporter", "DialogType", "-string", "none"},
		{"write", "com.apple.loginwindow", "TALLogoutSavesState", "-bool", "false"},
		{"write", "-g", "NSQuitAlwaysKeepsWindows", "-bool", "false"},
	}
	for _, pane := range setupAssistantPanes {
		writes = append(writes, []string{"write", "com.apple.SetupAssistant", pane, "-bool", "true"})
	}
	for _, stamp := range []struct {
		option string
		keys   []string
	}{{"-productVersion", setupAssistantVersions}, {"-buildVersion", setupAssistantBuilds}} {
		output, err := d.run(ctx, d.Tools.SwVers, stamp.option)
		value := strings.TrimSpace(string(output))
		if err != nil || value == "" {
			continue
		}
		for _, key := range stamp.keys {
			writes = append(writes, []string{"write", "com.apple.SetupAssistant", key, "-string", value})
		}
	}
	// The user's home and name are said, not inherited: the agent's are root's.
	home := filepath.Join(d.HomeRoot, d.desktopUserName())
	failed := 0
	for _, write := range writes {
		argv := append([]string{"asuser", user.uid}, d.AsUser...)
		argv = append(argv, user.uid, user.gid, "--", envTool, "HOME="+home, "USER="+d.desktopUserName(), d.Tools.Defaults)
		if _, err := d.run(ctx, d.Tools.Launchctl, append(argv, write...)...); err != nil {
			failed++
			d.Log.Printf("the desktop: %s could not be written: %v", strings.Join(write, " "), err)
		}
	}
	if failed > 0 {
		d.Log.Printf("the desktop: %d of %d of the desktop user's settings could not be written", failed, len(writes))
	}
	return nil
}

// envTool runs the desktop user's defaults with its own home and name.
const envTool = "/usr/bin/env"

// inVM says whether the agent runs in a VM (InVM, else macOS's kern.hv_vmm_present).
func (d *Driver) inVM() bool {
	if d.InVM != nil {
		return d.InVM()
	}
	present, err := unix.SysctlUint32("kern.hv_vmm_present")
	return err == nil && present == 1
}

// consoleSession is one session in ioreg's IOConsoleUsers, with its user id.
var consoleSession = regexp.MustCompile(`\{[^{}]*"kCGSSessionUserIDKey"=(\d+)[^{}]*\}`)

// desktopLocked says whether the login session of the user uid on the console shows the lock screen.
func (d *Driver) desktopLocked(ctx context.Context, uid string) (bool, error) {
	output, err := d.run(ctx, d.Tools.Ioreg, "-n", "Root", "-d1")
	if err != nil {
		return false, err
	}
	for _, session := range consoleSession.FindAllStringSubmatch(string(output), -1) {
		if session[1] == uid && strings.Contains(session[0], `"kCGSSessionOnConsoleKey"=Yes`) &&
			strings.Contains(session[0], `"CGSSessionScreenIsLocked"=Yes`) {
			return true, nil
		}
	}
	return false, nil
}
