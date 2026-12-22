//go:build !windows

// Package desktop runs desktop jobs: commands that need the macOS host's one desktop (the console
// user's login session: its screen, the simulators, end-to-end tests), asked for by a sandbox's runner.
// They run one at a time under the host's desktop lock, which QA's runs on the same host take too.
package desktop

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"net/http"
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
	// blockedFor is what else blocks the desktop, by its cause (BlockFor), each until UnblockFor.
	blockedFor map[string]error
	// holder is whose turn it is, nil for no one's of this process, and waiting who asked for one, the first one next.
	holder  *manifest.DesktopTurn
	waiting []*waiter

	// person is whether a person holds the desktop from a Watch window (HoldForPerson): no turn starts
	// meanwhile. personFile is the lock's file held for them, nil while another holds it. held is when each hold
	// started and ended, the last ones (ControlledSince).
	person     bool
	personFile *os.File
	held       []*hold
	watches    map[chan struct{}]struct{}
}

// hold is one time a person held the desktop: to is zero while they still do.
type hold struct{ from, to time.Time }

// maxHolds is how many of a person's holds the lock remembers.
const maxHolds = 100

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
	return l.holder == nil && !l.person && l.waiting[0] == waits
}

func (l *Lock) tellTurnsChanged() {
	if l.TurnsChanged != nil {
		l.TurnsChanged()
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	for watch := range l.watches {
		select {
		case watch <- struct{}{}:
		default:
		}
	}
}

// Watch is told each time whose turn it is, who waits or whether a person holds the desktop changes, until stop.
func (l *Lock) Watch() (changed <-chan struct{}, stop func()) {
	watch := make(chan struct{}, 1)
	l.mu.Lock()
	if l.watches == nil {
		l.watches = map[chan struct{}]struct{}{}
	}
	l.watches[watch] = struct{}{}
	l.mu.Unlock()
	return watch, func() {
		l.mu.Lock()
		delete(l.watches, watch)
		l.mu.Unlock()
	}
}

// ErrPersonHolds is a second person's hold refused: one person holds the desktop at a time.
var ErrPersonHolds = errors.New("another person holds this VM's desktop from their Watch window: they give it back first")

// HoldForPerson gives a person the desktop from a Watch window, at once: whatever holds it keeps it (a QA
// step under way runs again, ControlledSince), and no other turn starts until the function it answers gives
// it back. The lock's file is held for the person too, so another program waits as well: taken now when free, or
// handed over from the turn under them when it ends, or as soon as another program that holds it lets go
// (awaitFileForPerson). Another person's hold is refused (ErrPersonHolds).
func (l *Lock) HoldForPerson() (release func(), err error) {
	l.mu.Lock()
	if l.person {
		l.mu.Unlock()
		return nil, ErrPersonHolds
	}
	l.person = true
	own := &hold{from: time.Now()}
	l.held = append(l.held, own)
	if len(l.held) > maxHolds {
		l.held = l.held[len(l.held)-maxHolds:]
	}
	if l.holder == nil {
		if opened, err := os.OpenFile(l.Path, os.O_RDWR|os.O_CREATE, 0o644); err == nil {
			if syscall.Flock(int(opened.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) == nil {
				l.personFile = opened
			} else {
				go l.awaitFileForPerson(own, opened)
			}
		}
	}
	l.mu.Unlock()
	l.tellTurnsChanged()
	var once sync.Once
	return func() {
		once.Do(func() {
			l.mu.Lock()
			if l.personFile != nil {
				unlock(l.personFile)
				l.personFile = nil
			}
			l.person = false
			own.to = time.Now()
			l.wakeNext()
			l.mu.Unlock()
			l.tellTurnsChanged()
		})
	}, nil
}

// awaitFileForPerson waits for the lock's file another program holds as a person takes the desktop, and keeps it for them
// once that program lets go, so a third program, which polls for it, does not take it first. Given back once the hold ended
// meanwhile.
func (l *Lock) awaitFileForPerson(own *hold, file *os.File) {
	err := syscall.Flock(int(file.Fd()), syscall.LOCK_EX)
	for errors.Is(err, syscall.EINTR) {
		err = syscall.Flock(int(file.Fd()), syscall.LOCK_EX)
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	if err == nil && own.to.IsZero() && l.personFile == nil {
		l.personFile = file
		return
	}
	unlock(file)
}

// IsRunWaitingForPerson is whether a person holds the desktop while a turn waits for it: a run waits for the person.
func (l *Lock) IsRunWaitingForPerson() bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	if !l.person {
		return false
	}
	return slices.ContainsFunc(l.waiting, func(waits *waiter) bool { return waits.turn.Kind != "" })
}

// ControlledSince is whether a person held the desktop at any time since since: what a step did on it then
// is not only the step's.
func (l *Lock) ControlledSince(since time.Time) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	return slices.ContainsFunc(l.held, func(h *hold) bool { return h.to.IsZero() || h.to.After(since) })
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

// BlockFor has every Take answer reason, as Block does, until UnblockFor(cause): what blocks the desktop for cause (a home
// still open to the desktop user) is kept apart from Block's, so neither's end ends the other's.
func (l *Lock) BlockFor(cause string, reason error) {
	l.mu.Lock()
	if l.blockedFor == nil {
		l.blockedFor = map[string]error{}
	}
	_, before := l.blockedFor[cause]
	l.blockedFor[cause] = reason
	l.mu.Unlock()
	if !before && l.Changed != nil {
		l.Changed()
	}
}

// UnblockFor ends what BlockFor(cause) blocked.
func (l *Lock) UnblockFor(cause string) {
	l.mu.Lock()
	_, before := l.blockedFor[cause]
	delete(l.blockedFor, cause)
	l.mu.Unlock()
	if before && l.Changed != nil {
		l.Changed()
	}
}

// BlockedBy is what the desktop is blocked by (Block, BlockFor), nil when nothing.
func (l *Lock) BlockedBy() error {
	_, reason := l.BlockedByPass()
	return reason
}

// BlockedByPass is what the desktop is blocked by, with the pass that left it (Block); what BlockFor blocks it for, its
// first cause's, when Block does not, with no pass.
func (l *Lock) BlockedByPass() (pass string, reason error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.blocked != nil {
		return l.pass, l.blocked
	}
	for _, cause := range slices.Sorted(maps.Keys(l.blockedFor)) {
		return "", l.blockedFor[cause]
	}
	return "", nil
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
		l.mu.Lock()
		l.holder = nil
		if l.person && l.personFile == nil {
			// A person holds the desktop: the file goes on held for them, never let go for another program to take.
			l.personFile = file
		} else {
			unlock(file)
		}
		l.wakeNext()
		l.mu.Unlock()
		l.tellTurnsChanged()
	}, nil
}

func unlock(file *os.File) {
	_ = syscall.Flock(int(file.Fd()), syscall.LOCK_UN)
	file.Close()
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

// ControlledPath is where a runner asks whether a person held the desktop since a time: GET
// ?since=<RFC 3339> answers {"controlled": bool}. A QA step that walked while a person held it runs again.
const ControlledPath = "/run/desktop/controlled"

// ControlledHandler serves ControlledPath from lock.
func ControlledHandler(lock *Lock) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		since, err := time.Parse(time.RFC3339Nano, r.URL.Query().Get("since"))
		if r.Method != http.MethodGet || err != nil {
			answer(w, http.StatusBadRequest, map[string]string{"error": "GET with since, an RFC 3339 time"})
			return
		}
		answer(w, http.StatusOK, map[string]bool{"controlled": lock.ControlledSince(since)})
	})
}
