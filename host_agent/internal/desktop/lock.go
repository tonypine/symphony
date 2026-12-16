//go:build !windows

// Package desktop runs desktop jobs: commands that need the macOS host's one desktop (the console
// user's login session: its screen, the simulators, end-to-end tests), asked for by a sandbox's runner.
// They run one at a time under the host's desktop lock, which QA's runs on the same host take too.
package desktop

import (
	"context"
	"errors"
	"fmt"
	"os"
	"strconv"
	"sync"
	"syscall"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

// DefaultLockPath is the host's desktop lock, shared with QA's runner on the host.
const DefaultLockPath = "/var/run/symphony-desktop.lock"

// lockPoll is how often a job waiting for the lock tries again: flock cannot wait and be cancelled.
const lockPoll = 200 * time.Millisecond

// Lock is the host's desktop lock: an exclusive flock(2) on the file at Path, as
// scripts/ci/desktop-lock.sh takes it (DESKTOP_LOCK_FILE). The kernel frees it when its holder's
// descriptor closes, however the holder ends. The file's content only says who holds it, in the
// script's "key=value" lines, without a process group: the script stops a previous holder's group
// when it takes the lock, and the agent's jobs are not its to stop.
type Lock struct {
	Path string
	// Holder names who takes the lock, as the file says it while held.
	Holder string

	// Changed, when set, is told each time the desktop starts or stops being blocked, or is by another
	// program; the same program under another pid is no change.
	Changed func()

	mu      sync.Mutex
	blocked error
	// pass is the pass that left what the desktop is blocked by, "" when none is known to.
	pass string
}

// Block has every Take answer reason, those waiting included, until Unblock: what holds the desktop
// is not a job that ends by itself. pass is the pass that left it, "" when none is known to: it is kept with
// the reason, so no one is told of the one without the other.
func (l *Lock) Block(pass string, reason error) {
	l.mu.Lock()
	before := l.blocked
	l.pass, l.blocked = pass, reason
	l.mu.Unlock()
	if !uisession.SameHold(before, reason) && l.Changed != nil {
		l.Changed()
	}
}

// Unblock has Take wait for the lock again.
func (l *Lock) Unblock() { l.Block("", nil) }

// BlockedBy is what the desktop is blocked by (Block), nil when nothing.
func (l *Lock) BlockedBy() error {
	_, reason := l.BlockedByPass()
	return reason
}

// BlockedByPass is what the desktop is blocked by, with the pass that left it (Block).
func (l *Lock) BlockedByPass() (pass string, reason error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.pass, l.blocked
}

// Ensure makes the lock file when it is not there, readable by all (0644), so a QA pass that is not
// root opens it and takes the same lock; a file there is kept as it is.
func (l *Lock) Ensure() error {
	file, err := os.OpenFile(l.Path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o644)
	if errors.Is(err, os.ErrExist) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("the desktop lock: %w", err)
	}
	defer file.Close()
	return file.Chmod(0o644)
}

// Take waits for the lock until ctx ends, and answers the function that gives it back. It does not
// wait while the desktop is blocked (Block): it answers why.
func (l *Lock) Take(ctx context.Context) (release func(), err error) {
	file, err := os.OpenFile(l.Path, os.O_RDWR|os.O_CREATE, 0o644)
	writable := err == nil
	if errors.Is(err, os.ErrPermission) {
		// Another user's lock file: a read-only descriptor takes the lock as well.
		file, err = os.Open(l.Path)
	}
	if err != nil {
		return nil, fmt.Errorf("the desktop lock: %w", err)
	}
	for {
		if reason := l.BlockedBy(); reason != nil {
			file.Close()
			return nil, fmt.Errorf("the desktop is still held: %w", reason)
		}
		err := syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
		if err == nil {
			break
		}
		if !errors.Is(err, syscall.EWOULDBLOCK) && !errors.Is(err, syscall.EINTR) {
			file.Close()
			return nil, fmt.Errorf("the desktop lock: %w", err)
		}
		select {
		case <-ctx.Done():
			file.Close()
			return nil, ctx.Err()
		case <-time.After(lockPoll):
		}
	}
	if writable {
		holder := "runner=" + l.Holder + "\ncommand=desktop job\nstarted=" + strconv.FormatInt(time.Now().Unix(), 10) +
			"\npid=" + strconv.Itoa(os.Getpid()) + "\n"
		_ = file.Truncate(0)
		_, _ = file.WriteAt([]byte(holder), 0)
	}
	return func() {
		if writable {
			_ = file.Truncate(0)
		}
		_ = syscall.Flock(int(file.Fd()), syscall.LOCK_UN)
		file.Close()
	}, nil
}
