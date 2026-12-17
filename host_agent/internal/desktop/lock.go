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
	"slices"
	"strconv"
	"sync"
	"syscall"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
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

	// TurnsChanged, when set, is told each time whose turn it is, or who waits, changes (Turns).
	TurnsChanged func()

	mu      sync.Mutex
	blocked error
	// pass is the pass that left what the desktop is blocked by, "" when none is known to.
	pass string
	// holder is whose turn it is, nil for no one's of this process, and waiting who asked for one, the first one next.
	holder  *manifest.DesktopTurn
	waiting []*waiter
}

// waiter is a Take that waits. woken is told, without waiting for it, when it may be its turn.
type waiter struct {
	turn  manifest.DesktopTurn
	woken chan struct{}
}

// Turns is whose turn it is and who waits. The agent's own sweep, a turn of no kind, is nobody's.
func (l *Lock) Turns() *manifest.Desktop {
	l.mu.Lock()
	defer l.mu.Unlock()
	turns := &manifest.Desktop{Waiting: []manifest.DesktopTurn{}}
	if l.holder != nil && l.holder.Kind != "" {
		turns.Holder = l.holder
	}
	for _, waits := range l.waiting {
		if waits.turn.Kind != "" {
			turns.Waiting = append(turns.Waiting, waits.turn)
		}
	}
	return turns
}

func (l *Lock) join(turn manifest.DesktopTurn) *waiter {
	turn.Since = time.Now().UTC().Format(time.RFC3339)
	waits := &waiter{turn: turn, woken: make(chan struct{}, 1)}
	l.mu.Lock()
	l.waiting = append(l.waiting, waits)
	l.mu.Unlock()
	return waits
}

// leave takes waits off the line, as the holder from now on when it took the lock, and wakes the next one.
func (l *Lock) leave(waits *waiter, took bool) {
	l.mu.Lock()
	l.waiting = slices.DeleteFunc(l.waiting, func(other *waiter) bool { return other == waits })
	if took {
		turn := waits.turn
		turn.Since = time.Now().UTC().Format(time.RFC3339)
		l.holder = &turn
	}
	l.wakeNext()
	l.mu.Unlock()
	l.tellTurnsChanged()
}

// wakeNext is called with mu held.
func (l *Lock) wakeNext() {
	if len(l.waiting) > 0 {
		select {
		case l.waiting[0].woken <- struct{}{}:
		default:
		}
	}
}

func (l *Lock) isNext(waits *waiter) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.holder == nil && l.waiting[0] == waits
}

func (l *Lock) tellTurnsChanged() {
	if l.TurnsChanged != nil {
		l.TurnsChanged()
	}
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

// Take waits for the lock until ctx ends, and answers the function that gives it back. Those that ask in this process have
// it in the order they asked; one of another program has it when the file is free. It does not
// wait while the desktop is blocked (Block): it answers why.
func (l *Lock) Take(ctx context.Context, turn manifest.DesktopTurn) (release func(), err error) {
	file, err := os.OpenFile(l.Path, os.O_RDWR|os.O_CREATE, 0o644)
	writable := err == nil
	if errors.Is(err, os.ErrPermission) {
		// Another user's lock file: a read-only descriptor takes the lock as well.
		file, err = os.Open(l.Path)
	}
	if err != nil {
		return nil, fmt.Errorf("the desktop lock: %w", err)
	}
	if err := l.wait(ctx, file, turn); err != nil {
		file.Close()
		return nil, err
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
		l.mu.Lock()
		l.holder = nil
		l.wakeNext()
		l.mu.Unlock()
		l.tellTurnsChanged()
	}, nil
}

// wait is until turn came: it is the next one, and no other program has it.
func (l *Lock) wait(ctx context.Context, file *os.File, turn manifest.DesktopTurn) error {
	waits := l.join(turn)
	took, told := false, false
	defer func() { l.leave(waits, took) }()
	for {
		if reason := l.BlockedBy(); reason != nil {
			return fmt.Errorf("the desktop is still held: %w", reason)
		}
		if l.isNext(waits) {
			err := syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
			if err == nil {
				took = true
				return nil
			}
			if !errors.Is(err, syscall.EWOULDBLOCK) && !errors.Is(err, syscall.EINTR) {
				return fmt.Errorf("the desktop lock: %w", err)
			}
		}
		if !told {
			// Only of one that does wait: most have it at once.
			told = true
			l.tellTurnsChanged()
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-waits.woken:
		case <-time.After(lockPoll):
		}
	}
}
