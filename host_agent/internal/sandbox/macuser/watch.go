//go:build !windows

package macuser

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/vmsession"
)

// WatchedDesktop is the VM's desktop as a person's Watch window sees it (vmsession.Desktop): a JPEG of it each
// time it is asked, and, while the person holds control, their events posted to it by the input helper.
func (d *Driver) WatchedDesktop() vmsession.Desktop {
	return &watchedDesktop{driver: d}
}

type watchedDesktop struct {
	driver *Driver
}

// Picture is the whole desktop, or the front app's window, which the input helper names (`--front-window`).
func (w *watchedDesktop) Picture(ctx context.Context, view string) ([]byte, error) {
	if view != vmsession.ViewApp {
		return w.driver.capture(ctx, "jpg")
	}
	window, err := w.driver.frontWindow(ctx)
	if err != nil {
		return nil, err
	}
	return w.driver.capture(ctx, "jpg", "-o", "-l", window)
}

// frontWindow is the id of the front app's window, as the input helper reads it in the desktop user's session.
func (d *Driver) frontWindow(ctx context.Context) (string, error) {
	console, found, err := d.consoleUser(ctx)
	if err != nil {
		return "", err
	}
	if !found || console.name != d.desktopUserName() {
		return "", errors.New("the desktop user is not at the desktop")
	}
	argv := append([]string{"asuser", console.uid}, d.AsUser...)
	argv = append(argv, console.uid, console.gid, "--", d.inputHelperProgram(), "--front-window")
	said, err := d.run(ctx, d.Tools.Launchctl, argv...)
	if err != nil {
		return "", fmt.Errorf("reading the front window: %w", err)
	}
	window := strings.TrimSpace(string(said))
	if _, err := strconv.Atoi(window); err != nil {
		return "", errors.New("no app has a window on the desktop")
	}
	return window, nil
}

func (d *Driver) inputHelperProgram() string {
	return filepath.Join(d.inputHelperApp(), "Contents", "MacOS", "SymphonyInput")
}

func (w *watchedDesktop) RunWaiting() bool { return w.driver.Desktop.Lock.IsRunWaitingForPerson() }
func (w *watchedDesktop) Watch() (<-chan struct{}, func()) {
	return w.driver.Desktop.Lock.Watch()
}

// TakeControl holds the desktop for the person (desktop.Lock.HoldForPerson) and starts the input helper in the
// desktop's session, as its user.
func (w *watchedDesktop) TakeControl(ctx context.Context) (vmsession.Hands, error) {
	d := w.driver
	helper := d.inputHelperProgram()
	if _, err := os.Stat(helper); err != nil {
		return nil, fmt.Errorf("this VM has no input helper: one made before Symphony gave control of the desktop needs a recreate")
	}
	console, found, err := d.consoleUser(ctx)
	if err != nil {
		return nil, err
	}
	if !found || console.name != d.desktopUserName() {
		return nil, errors.New("the desktop user is not at the desktop")
	}
	release, err := d.Desktop.Lock.HoldForPerson()
	if err != nil {
		return nil, err
	}
	argv := append([]string{"asuser", console.uid}, d.AsUser...)
	argv = append(argv, console.uid, console.gid, "--", helper)
	// Not tied to ctx: the helper lives as long as the person holds control.
	command := exec.Command(d.Tools.Launchctl, argv...)
	command.Dir, command.Env = "/", []string{"PATH=" + searchPath, "USER=" + console.name}
	command.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	stdin, err := command.StdinPipe()
	if err != nil {
		release()
		return nil, err
	}
	var said bytes.Buffer
	command.Stdout, command.Stderr = &said, &said
	if err := command.Start(); err != nil {
		release()
		return nil, fmt.Errorf("starting the input helper: %w", err)
	}
	group := command.Process.Pid
	hands := &inputHands{
		stdin: stdin, release: release, stopped: make(chan error, 1), exited: make(chan struct{}), grace: 2 * time.Second,
		kill: func() { _ = syscall.Kill(-group, syscall.SIGKILL) },
	}
	go func() {
		// Waited for, its output is all there: what it said is why it stopped.
		waited := command.Wait()
		close(hands.exited)
		hands.stopped <- helperStopped(waited, said.String())
	}()
	return hands, nil
}

// helperStopped is why the input helper ended, in its own words when it said any.
func helperStopped(waited error, said string) error {
	if said = strings.TrimSpace(said); said != "" {
		return fmt.Errorf("the input helper stopped: %s", said)
	}
	if waited != nil {
		return fmt.Errorf("the input helper stopped: %w", waited)
	}
	return errors.New("the input helper stopped")
}

// inputHands are the person's, through the input helper's standard input. exited is closed once the helper was
// waited for; kill ends its process group, grace after Release while it still runs.
type inputHands struct {
	mu      sync.Mutex
	stdin   io.WriteCloser
	release func()
	once    sync.Once
	stopped chan error
	exited  chan struct{}
	grace   time.Duration
	kill    func()
}

func (h *inputHands) Stopped() <-chan error { return h.stopped }

func (h *inputHands) Send(event json.RawMessage) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	_, err := h.stdin.Write(append(bytes.TrimSpace(event), '\n'))
	return err
}

// Release ends the helper and gives the desktop back.
func (h *inputHands) Release() {
	h.once.Do(func() {
		h.mu.Lock()
		h.stdin.Close()
		h.mu.Unlock()
		time.AfterFunc(h.grace, func() {
			select {
			case <-h.exited:
				// Ended: its group number may be another program's by now.
			default:
				h.kill()
			}
		})
		h.release()
	})
}
