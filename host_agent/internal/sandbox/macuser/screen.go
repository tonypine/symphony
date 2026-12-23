//go:build !windows

package macuser

import (
	"bytes"
	"context"
	_ "embed"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/beneath"
)

// screenScript checks that a test can use the desktop: nothing covers it, and its screen is the
// 2560x1440 the VM was made with (tart, ensureDisplaySize). On a smaller one an app's window is cut off
// or shrunk, so a test and a picture have less in them than the app shows.
//
//go:embed screen.swift
var screenScript string

// coveredExit is the screen script's exit when something covers the desktop, tooSmallExit when its
// screen is too small, and askedExit when macOS asks a question over it (screen.swift).
const (
	coveredExit  = 3
	tooSmallExit = 4
	askedExit    = 5
)

// errDesktopCovered refuses a job on a desktop the lock screen, Setup Assistant or a system dialog
// covers: a test finds nothing of the app under it.
var errDesktopCovered = errors.New("the desktop is covered")

// errDesktopAsked is a question macOS asks over the desktop: whether a program may find devices on the
// local network, say, or that one quit unexpectedly.
var errDesktopAsked = errors.New("the desktop is covered by a question")

// errScreenTooSmall refuses a job on a screen smaller than the VM's.
var errScreenTooSmall = errors.New("the desktop's screen is too small")

// screenTimeout bounds the script, which swift compiles each time: over 20 seconds on a busy machine.
// It is not of the job's time, and is under what the runner waits past that.
const screenTimeout = time.Minute

// openDesktop readies the desktop for a job or a session of owner's (openHome), which holds the desktop lock:
// it refuses a desktop behind the lock screen, covered by a first-login window or system dialog, which
// no test gets past, or on a screen too small (checkDesktop), then opens the home.
func (d *Driver) openDesktop(owner, home string) func() (func(), error) {
	open := d.openHome(owner, home)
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
		if err := d.checkDesktop(ctx); err != nil {
			return nil, err
		}
		return open()
	}
}

// questionsProgram shows, as the desktop user, the questions macOS asks in dialogs of its own.
const questionsProgram = "UserNotificationCenter"

// checkDesktop reads the desktop (readDesktop). A question macOS asks over it was left by what had the
// desktop before, or by a program without a window: the one that calls holds the desktop lock, and nobody
// is there to answer. So the question is taken down unanswered, which is said, and the desktop is read
// again: one still asked refuses the job.
func (d *Driver) checkDesktop(ctx context.Context) error {
	err := d.readDesktop(ctx)
	if !errors.Is(err, errDesktopAsked) {
		return err
	}
	console, _, consoleErr := d.consoleUser(ctx)
	if consoleErr != nil {
		return consoleErr
	}
	// pkill answers 1 when nothing matched.
	if _, err := d.run(ctx, d.Tools.Pkill, "-x", "-U", console.uid, questionsProgram); err != nil && exitCode(err) != 1 {
		return fmt.Errorf("taking down the question macOS asks over the desktop: %w", err)
	}
	d.Log.Printf("a question macOS asked over the desktop was taken down, unanswered, before a job or a session")
	return d.readDesktop(ctx)
}

// readDesktop runs the screen script in the desktop user's session, as that user: what covers the
// desktop, then its size. The screen of a desktop user the agent was told to use as it is
// (UseExistingDesktopUser), a person's or a CI VM's, has the size it has: only what covers it is checked.
func (d *Driver) readDesktop(ctx context.Context) error {
	console, found, err := d.consoleUser(ctx)
	if err != nil || !found || console.name != d.desktopUserName() {
		return err
	}
	argv := append([]string{"asuser", console.uid}, d.AsUser...)
	argv = append(argv, console.uid, console.gid, "--", d.Tools.Swift, "-")
	command := exec.CommandContext(ctx, d.Tools.Launchctl, argv...)
	// The folder and the environment are nobody's: the script reads neither.
	command.Dir, command.Env = "/", []string{"PATH=" + searchPath, "USER=" + console.name, "TMPDIR=/tmp"}
	if d.existingDesktopUser {
		command.Env = append(command.Env, "SYMPHONY_DESKTOP_CHECK_ONLY=1")
	}
	command.Stdin = strings.NewReader(screenScript)
	var output bytes.Buffer
	command.Stdout, command.Stderr = &output, &output
	command.WaitDelay = time.Second
	if err := command.Run(); err != nil {
		var exit *exec.ExitError
		said := strings.TrimSpace(output.String())
		switch {
		case errors.As(err, &exit) && exit.ExitCode() == coveredExit:
			return fmt.Errorf("%w: %s", errDesktopCovered, said)
		case errors.As(err, &exit) && exit.ExitCode() == askedExit:
			return fmt.Errorf("%w: %s", errDesktopAsked, said)
		case errors.As(err, &exit) && exit.ExitCode() == tooSmallExit:
			return fmt.Errorf("%w: %s", errScreenTooSmall, said)
		}
		return fmt.Errorf("checking the desktop: %w: %s", err, said)
	}
	return nil
}

// Screenshot writes a PNG of the whole desktop, as its user sees it, to out: the read a person makes
// with `symphony host screenshot`. It changes nothing and waits for no desktop job.
func (d *Driver) Screenshot(ctx context.Context, out io.Writer) error {
	contents, err := d.capture(ctx, "png")
	if err != nil {
		return err
	}
	_, err = out.Write(contents)
	return err
}

// capture is a picture of the whole desktop, as its user sees it, in format (png or jpg); more are screencapture's
// own options (a window's: -o -l <id>).
func (d *Driver) capture(ctx context.Context, format string, more ...string) ([]byte, error) {
	console, found, err := d.consoleUser(ctx)
	if err != nil {
		return nil, err
	}
	if !found {
		return nil, errors.New("nobody is at the desktop")
	}
	// Only the desktop user's session has the approval: a capture in another's raises macOS's prompt.
	if console.name != d.desktopUserName() {
		return nil, fmt.Errorf("%s is at the desktop, not %s", console.name, d.desktopUserName())
	}
	// The user's own folder under /tmp: the capture writes the picture as that user.
	folder, err := os.MkdirTemp("/tmp", "symphony-screenshot")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(folder)
	if _, err := d.run(ctx, d.Tools.Chown, console.owner(), folder); err != nil {
		return nil, err
	}
	picture := filepath.Join(folder, "desktop."+format)
	argv := append([]string{"asuser", console.uid}, d.AsUser...)
	argv = append(argv, console.uid, console.gid, "--", screenCaptureTool, "-x", "-t", format)
	argv = append(append(argv, more...), picture)
	if _, err := d.run(ctx, d.Tools.Launchctl, argv...); err != nil {
		return nil, fmt.Errorf("capturing the desktop of %s: %w", console.name, err)
	}
	contents, err := readOwn(folder, filepath.Base(picture))
	if err != nil {
		return nil, fmt.Errorf("capturing the desktop of %s: %w", console.name, err)
	}
	return contents, nil
}

// maxPicture bounds the desktop's picture.
const maxPicture = 256 << 20

// readOwn reads name in folder, which root made in /tmp and gave to a user: only a file of that user's own.
func readOwn(folder, name string) ([]byte, error) {
	opened, err := beneath.Open(filepath.Dir(folder), filepath.Base(folder))
	if err != nil {
		return nil, err
	}
	defer opened.Close()
	owner, err := opened.Owner()
	if err != nil {
		return nil, err
	}
	return opened.Read(name, []int{owner}, maxPicture)
}

// screenCaptureTool is macOS's own.
const screenCaptureTool = "/usr/sbin/screencapture"
