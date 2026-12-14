//go:build !windows

package macuser

import (
	"bytes"
	"context"
	_ "embed"
	"fmt"
	"os/exec"
	"strings"
	"time"
)

// screenScript gives the login session a screen that holds the Symphony app's window, when its own
// is smaller: a Mac VM's guest starts at 1024x768 whatever screen its VM has (tart), and macOS shrinks a
// window to the screen it opens on, so a window test finds less in it than the app shows.
//
//go:embed screen.swift
var screenScript string

// screenTimeout bounds the script, which swift compiles each time. It is not of the job's time, and
// is under what the runner waits past that.
const screenTimeout = 20 * time.Second

// openDesktop readies the desktop for a job or a session of ticket's, which holds the desktop lock:
// it refuses a desktop behind the lock screen, which no test gets past, then sets the desktop's
// screen (growScreen) and opens the ticket's home (openHome). A screen that could not be set stops
// nothing: a test that needs more of it says so itself.
func (d *Driver) openDesktop(ticket, home string) func() (func(), error) {
	open := d.openHome(ticket, home)
	return func() (func(), error) {
		ctx, cancel := context.WithTimeout(context.Background(), screenTimeout)
		defer cancel()
		if console, found, err := d.consoleUser(ctx); err == nil && found && console.name == d.desktopUserName() {
			if locked, err := d.desktopLocked(ctx, console.uid); err != nil {
				return nil, fmt.Errorf("whether the desktop is locked: %w", err)
			} else if locked {
				return nil, fmt.Errorf("%s is at the desktop behind the lock screen, which no test gets past", console.name)
			}
		}
		if err := d.growScreen(ctx); err != nil {
			d.Log.Printf("the desktop's screen could not be set: %v", err)
		}
		return open()
	}
}

// growScreen runs the screen script in the desktop user's session, as that user. A desktop user the
// agent was told to use as it is (UseExistingDesktopUser) keeps its screen: it is a person's, or a
// CI VM's.
func (d *Driver) growScreen(ctx context.Context) error {
	if d.existingDesktopUser {
		return nil
	}
	console, found, err := d.consoleUser(ctx)
	if err != nil || !found || console.name != d.desktopUserName() {
		return err
	}
	argv := append([]string{"asuser", console.uid}, d.AsUser...)
	argv = append(argv, console.uid, console.gid, "--", d.Tools.Swift, "-")
	command := exec.CommandContext(ctx, d.Tools.Launchctl, argv...)
	// The folder and the environment are nobody's: the script reads neither.
	command.Dir, command.Env = "/", []string{"PATH=" + searchPath, "USER=" + console.name, "TMPDIR=/tmp"}
	command.Stdin = strings.NewReader(screenScript)
	var output bytes.Buffer
	command.Stdout, command.Stderr = &output, &output
	command.WaitDelay = time.Second
	if err := command.Run(); err != nil {
		return fmt.Errorf("%w: %s", err, strings.TrimSpace(output.String()))
	}
	if said := strings.TrimSpace(output.String()); said != "" {
		d.Log.Printf("the desktop's screen: %s", said)
	}
	return nil
}
