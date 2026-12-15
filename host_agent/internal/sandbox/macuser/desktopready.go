//go:build !windows

package macuser

import (
	"bytes"
	"context"
	_ "embed"
	"errors"
	"fmt"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

// A desktop job needs a desktop a test can use: the desktop user's session open, unlocked, with no
// first-login window, dialog or notification over it. A user the agent made gets that at every agent
// start and before each sandbox (readyDesktop), before its first login as after, from two scripts that
// CI and QA VMs run too (scripts/qa/vm-hygiene.sh): desktop-root.sh, the Mac's part, as root, and
// desktop-user.sh, the user's, as the user. Each says what it does.
//
// A user the agent was told to use as it is, or one it did not make, is never changed. Whatever the
// user, a desktop job is refused while the desktop is locked (desktopLocked) or covered (screen.swift).

//go:embed desktop-root.sh
var desktopRootScript string

//go:embed desktop-user.sh
var desktopUserScript string

// scriptTimeout bounds each desktop script, which runs under the desktop user's lock: the two are
// under the minute the agent's start gives the desktop user.
const scriptTimeout = 25 * time.Second

// scriptPath is the desktop scripts' PATH: ScriptPath, else macOS's own tools.
func (d *Driver) scriptPath() string {
	if d.ScriptPath != "" {
		return d.ScriptPath
	}
	return "/usr/bin:/bin:/usr/sbin:/sbin"
}

// readyDesktop runs the desktop scripts for the desktop user, one the agent made. Only a lock at
// login left in place stops it (and so the agent's start or a sandbox): a step that failed is logged and
// answered as unset, which fails a host VM's provisioning (`symphony-agent desktop-user`); the desktop is
// checked before each job.
func (d *Driver) readyDesktop(ctx context.Context, user account) (unset, err error) {
	name := d.desktopUserName()
	rootCtx, cancel := context.WithTimeout(ctx, scriptTimeout)
	defer cancel()
	root := exec.CommandContext(rootCtx, "/bin/bash", "-s", name)
	root.Dir = "/"
	root.Env = []string{"PATH=" + d.scriptPath(), "LOGINWINDOW_PREFERENCES=" + d.LoginWindowPreferences, "DESKTOP_STEPS=1"}
	unset = d.runDesktopScript(root, desktopRootScript, "the Mac's part")
	if _, err := d.run(ctx, d.Tools.Defaults, "read", d.LoginWindowPreferences, lockedAtLogin); err == nil {
		return unset, fmt.Errorf("loginwindow still logs %s in behind the lock screen (%s)", name, lockedAtLogin)
	}
	// The user's home and name are said, not inherited: the agent's are root's.
	home := filepath.Join(d.HomeRoot, name)
	argv := append([]string{"asuser", user.uid}, d.AsUser...)
	argv = append(argv, user.uid, user.gid, "--", envTool, "HOME="+home, "USER="+name, "PATH="+d.scriptPath(), "DESKTOP_STEPS=1", "/bin/bash", "-s")
	userCtx, cancelUser := context.WithTimeout(ctx, scriptTimeout)
	defer cancelUser()
	own := exec.CommandContext(userCtx, d.Tools.Launchctl, argv...)
	own.Dir = "/"
	return errors.Join(unset, d.runDesktopScript(own, desktopUserScript, "the user's part")), nil
}

// runDesktopScript runs one desktop script; what failed in it is logged and answered.
func (d *Driver) runDesktopScript(command *exec.Cmd, script, part string) error {
	command.Stdin = strings.NewReader(script)
	var output bytes.Buffer
	command.Stdout, command.Stderr = &output, &output
	command.WaitDelay = time.Second
	err := command.Run()
	said, last := splitSteps(output.String())
	if err == nil {
		if said != "" {
			d.Log.Printf("the desktop, %s: %s", part, said)
		}
		return nil
	}
	if command.ProcessState == nil || command.ProcessState.ExitCode() < 0 {
		said = strings.TrimSpace(said + "\nstopped at: " + last)
	}
	err = fmt.Errorf("the desktop, %s: %w: %s", part, err, said)
	d.Log.Print(err)
	return err
}

// splitSteps is what a desktop script said beyond the steps it named ("-- "), and the last step named.
func splitSteps(output string) (said, last string) {
	var lines []string
	for _, line := range strings.SplitAfter(output, "\n") {
		if step, named := strings.CutPrefix(line, "-- "); named {
			last = strings.TrimSpace(step)
		} else {
			lines = append(lines, line)
		}
	}
	return strings.TrimSpace(strings.Join(lines, "")), last
}

// envTool runs the desktop user's script with its own home and name.
const envTool = "/usr/bin/env"

// lockedAtLogin is loginwindow's key that logs the auto-login user in behind the lock screen.
const lockedAtLogin = "autoLoginUserScreenLocked"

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
