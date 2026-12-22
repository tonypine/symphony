//go:build !windows

package desktop

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// Session is a UI adapter run on the desktop for a QA pass: a long-lived desktop job whose stdin
// and stdout are the UI driver protocol, relayed to the run's runner (package uisession). Adapter
// is its command as the host runs it, already wrapped to run as the desktop user (sandbox/macuser),
// in Dir with Env as its whole environment. Pass is the QA pass it belongs to: a pass's sessions
// (its primary app and a catalog app it opens beside it) share the desktop lock. Open, when set,
// runs once for the pass, when its first session has taken the lock, before the adapter: it opens
// what the pass's adapters read (the sandbox's home, where the run's builds are), and the close it
// answers runs when the pass's last session ends, before the lock is given back. Stderr, when set,
// is given all the adapter writes on its standard error (and the processes it started that kept it),
// read to the end before Wait answers, or for stderrDrainGrace past the adapter's end at most.
type Session struct {
	Adapter []string
	Dir     string
	Env     []string
	Pass    string
	// Turn says whose pass it is (Lock.Turns).
	Turn manifest.DesktopTurn
	Open func() (close func(), err error)
	// Home, when set, takes what the pass holds alone besides the desktop (its sandbox's home), once, before its first
	// session waits for the desktop lock (Job.Home); what it answers runs when the pass's leftovers were ended, what it
	// opened closed and the lock given back. Its note is logged, and written to Stderr, the session's record.
	Home   HomeHold
	Stderr io.Writer
}

// sessionStopGrace is how long a closed session's adapter has to end once its input ends, and then
// once its group is sent TERM, before its group is killed.
var sessionStopGrace = 5 * time.Second

// stderrDrainGrace is how long an adapter's stderr is read past its end, its group killed: a process
// it started in a session of its own may hold the pipe open.
var stderrDrainGrace = time.Second

// Sessions runs desktop sessions under the host's desktop lock, held per QA pass: the first session
// of a pass takes it, waiting for another pass's to end, and the pass's last session to end gives
// it back. Desktop jobs (Jobs) take the same lock.
type Sessions struct {
	Lock *Lock
	// User is the account a session runs as, which must be the one at the desktop.
	User string
	// Console answers who is logged in at the desktop, "" when no one is.
	Console func(ctx context.Context) (string, error)
	// Processes lists User's processes (UserProcesses), or answers NotSwept. When set, a pass ends
	// every one outside the login session when it takes the desktop and when it gives it back (sweep).
	// Signal sends them a signal; syscall.Kill when unset. LeftoverGrace is how long they have between
	// TERM and KILL; 2 s when unset. RunFolders start the path of every program a run or its apps can
	// have put there.
	Processes     func(ctx context.Context) ([]Process, error)
	Signal        func(pid int, signal syscall.Signal) error
	LeftoverGrace time.Duration
	RunFolders    []string
	// Launchd, when set, is User's launchd, whose jobs a sweep unloads when what held the desktop loaded
	// them (launchdjobs.go).
	Launchd Launchd
	// LaunchAgents, when set, is User's LaunchAgents folder: a folder no user can swap, then the steps to it (beneath.Open).
	// What a GitHub job's step put there goes at its end (steps.go).
	LaunchAgents []string
	// StepRecordPath is where the record of a GitHub job's step at the desktop is kept (steps.go): a folder root's alone
	// that a restart keeps; beside the lock when unset. Boot names the boot the agent runs in (bootID when unset): a
	// record from an earlier one holds pids a restart ended.
	StepRecordPath string
	Boot           func() (string, error)
	// PutBack, when set, puts back what a pass's adapters changed of the desktop itself (its appearance)
	// and left, no adapter running any more, and checks it: it answers why that is not known ("" when it
	// looked), and what is still changed (uisession.StillRunning). It runs at the end of every sweep.
	PutBack func(ctx context.Context) (unchecked string, err error)
	// Log, when set, says why the desktop stays held after a pass, and when it is given back.
	Log *log.Logger

	mu     sync.Mutex
	passes map[string]*passHold
	// ends is the last end of each pass this agent saw: one small record a pass, kept so an end asked
	// for again is answered again.
	ends map[string]*passEnd
	// sweeping keeps two sweeps apart.
	sweeping sync.Mutex
	// unnamed numbers the sessions that name no pass, each its own.
	unnamed atomic.Int64
	// after counts what the passes run once they gave the lock back (Session.Home).
	after sync.WaitGroup
}

// Drain waits for what the passes run once they gave the lock back (Session.Home): the hand-backs of their homes.
func (s *Sessions) Drain() { s.after.Wait() }

// passHold is one pass's hold on the desktop lock: taken by its first session, kept while any of
// its sessions lives or waits.
type passHold struct {
	sessions int
	taken    chan struct{}
	left     chan struct{}
	release  func()
	closed   func()
	// after is what Session.Home answered, run once the lock was given back.
	after func()
	err   error
	// keptAlive are the programs that started again each time they were ended before the pass opened
	// anything: not the pass's (sweep).
	keptAlive map[string]bool
}

// passEnd is the end of a pass's hold: done once its leftovers were swept. What the last sweep found is
// under mu: unswept why it did not look, err what it could not end, and release how to give the desktop
// back, nil once it was.
type passEnd struct {
	// pass is the pass that ended, "" for a session that named none and for the agent's start.
	pass      string
	done      chan struct{}
	keptAlive map[string]bool

	mu      sync.Mutex
	unswept string
	err     error
	release func()
}

// sweepAgainEvery is how often a desktop held by processes that would not end is swept again.
var sweepAgainEvery = 10 * time.Second

// Start runs session's adapter holding the desktop lock for its pass, and answers its stdio: reads
// are the adapter's stdout, writes its stdin, and Close ends it (its input closed, then its process
// group stopped). The lock is the pass's until its last session ends, whether it is closed, the
// adapter exits or crashes. A session is refused while anyone but User is at the desktop.
func (s *Sessions) Start(ctx context.Context, session Session) (io.ReadWriteCloser, error) {
	if len(session.Adapter) == 0 {
		return nil, errors.New("a desktop session needs an adapter to run")
	}
	console, err := s.Console(ctx)
	if err != nil {
		return nil, fmt.Errorf("who is at the desktop: %w", err)
	}
	if console != s.User {
		if console == "" {
			return nil, fmt.Errorf("no one is logged in at the desktop: a desktop session runs only as %s", s.User)
		}
		return nil, fmt.Errorf("the desktop belongs to %q, not %s: a desktop session runs only as %s", console, s.User, s.User)
	}
	leave, err := s.hold(ctx, session, session.Turn)
	if err != nil {
		return nil, err
	}
	running, err := launch(session, leave)
	if err != nil {
		leave()
		return nil, err
	}
	return running, nil
}

// unnamed starts the name a session that names no pass holds the desktop under.
const unnamed = "\x00"

// hold joins pass's hold on the desktop lock, taking the lock for a pass that holds none (and
// opening what open opens), and answers how to leave it: the last to leave closes it and gives the
// lock back.
func (s *Sessions) hold(ctx context.Context, session Session, turn manifest.DesktopTurn) (leave func(), err error) {
	pass, home, open := session.Pass, session.Home, session.Open
	if pass == "" {
		pass = unnamed + strconv.FormatInt(s.unnamed.Add(1), 10)
	}
	s.mu.Lock()
	if s.passes == nil {
		s.passes = map[string]*passHold{}
	}
	held := s.passes[pass]
	first := held == nil
	if first {
		held = &passHold{taken: make(chan struct{}), left: make(chan struct{})}
		s.passes[pass] = held
	}
	held.sessions++
	s.mu.Unlock()

	if first {
		var release func()
		var err error
		if home != nil {
			var note string
			if held.after, note, err = home(ctx); note != "" {
				s.logf("desktop: pass %s: %s", pass, note)
				// The pass's record: what its session's stderr keeps comes back with its end.
				if session.Stderr != nil {
					fmt.Fprintln(session.Stderr, note)
				}
			}
		}
		if err == nil {
			release, err = s.Lock.Take(ctx, turn)
		}
		if err == nil {
			// What was left by anything that did not end its own (another program's run) is ended here.
			var comeBack []Process
			if comeBack, _, err = s.sweep(nil); err != nil {
				release()
				release, err = nil, fmt.Errorf("the desktop is still held: %w", err)
			}
			held.keptAlive = map[string]bool{}
			for _, process := range comeBack {
				held.keptAlive[process.Path] = true
			}
			if err == nil {
				s.rememberJobs()
			}
		}
		var closed func()
		if err == nil && open != nil {
			if closed, err = open(); err != nil {
				s.forgetJobs()
				release()
				release, closed = nil, nil
			}
		}
		s.mu.Lock()
		held.release, held.closed, held.err = release, closed, err
		close(held.taken)
		s.mu.Unlock()
	} else {
		select {
		case <-held.taken:
		case <-ctx.Done():
			s.leave(pass, held)
			return nil, ctx.Err()
		}
	}
	if held.err != nil {
		s.leave(pass, held)
		return nil, held.err
	}
	var once sync.Once
	return func() { once.Do(func() { s.leave(pass, held) }) }, nil
}

// leave takes one session off pass's hold; the last one closes what the pass opened, ends the
// desktop user's leftover processes and gives the lock back, or forgets a hold whose take failed.
// While a leftover will not end, the lock is kept and every take answers which one (Lock.Block),
// until a later sweep finds it gone.
func (s *Sessions) leave(pass string, held *passHold) {
	s.mu.Lock()
	held.sessions--
	last := held.sessions == 0
	if last && s.passes[pass] == held {
		delete(s.passes, pass)
	}
	var end *passEnd
	if last && held.release != nil {
		end = &passEnd{done: make(chan struct{}), keptAlive: held.keptAlive}
		if !strings.HasPrefix(pass, unnamed) {
			end.pass = pass
		}
		if s.ends == nil {
			s.ends = map[string]*passEnd{}
		}
		s.ends[pass] = end
	}
	if last {
		close(held.left)
	}
	s.mu.Unlock()
	if !last {
		return
	}
	if held.after != nil {
		s.after.Add(1)
		// After the lock is given back (or kept by a leftover that will not end), on its own: no one waits for it.
		defer func() {
			go func() {
				defer s.after.Done()
				held.after()
			}()
		}()
	}
	if held.closed != nil {
		// What the pass left is ended before what it opened closes, as for a job: a process of the pass's left
		// running could make more in what is handed back after.
		if _, _, err := s.sweep(held.keptAlive); err != nil {
			s.logf("desktop: pass %s: what it left before its close: %v", pass, err)
		}
		held.closed()
	}
	if end == nil {
		return
	}
	s.finish("pass "+pass, end, held.release)
}

// finish sweeps after what held the desktop (who), gives the lock back and says end done; while
// something will not end, the lock is kept, and swept again until it can be given back.
func (s *Sessions) finish(who string, end *passEnd, release func()) {
	end.release = release
	if err := s.settle(end); err != nil {
		s.logf("desktop: kept held after %s: %v", who, err)
		every := sweepAgainEvery
		go func() {
			for {
				time.Sleep(every)
				if s.settle(end) == nil {
					s.logf("desktop: nothing left by %s holds it any more: it is given back", who)
					return
				}
			}
		}()
	}
	close(end.done)
}

// settle sweeps for an end whose desktop was not given back yet, and gives it back when nothing is
// left; else every take answers what is (Lock.Block). It answers what the desktop is held by now.
func (s *Sessions) settle(end *passEnd) error {
	end.mu.Lock()
	defer end.mu.Unlock()
	if end.release == nil {
		return nil
	}
	_, end.unswept, end.err = s.sweep(end.keptAlive)
	if end.err != nil {
		s.Lock.Block(end.pass, end.err)
		return end.err
	}
	s.forgetJobs()
	end.release()
	end.release = nil
	s.Lock.Unblock()
	return nil
}

// AwaitEnd waits until every session of pass has ended and its leftovers were swept, and answers
// what is so now: unchecked is why no one looked for what it left ("" when the sweep did), and err what
// still runs, or that it could not be listed (uisession.NotChecked), swept again at this call. Asked again,
// it answers again. An end that is not there by ctx's is unchecked: nothing is known to run.
func (s *Sessions) AwaitEnd(ctx context.Context, pass string) (unchecked string, err error) {
	waitedForSweep := false
	for {
		s.mu.Lock()
		held, end := s.passes[pass], s.ends[pass]
		s.mu.Unlock()
		var waited chan struct{}
		switch {
		case held != nil:
			waited = held.left
		case end != nil:
			waited = end.done
		default:
			return "this agent holds no record of the pass on its desktop (it started since)", nil
		}
		select {
		case <-waited:
		default:
			waitedForSweep = true
		}
		select {
		case <-waited:
		case <-ctx.Done():
			return fmt.Sprintf("its sessions had not ended, or the desktop's sweep after them: %v", ctx.Err()), nil
		}
		if held == nil {
			// What a sweep this call waited for found is as it is now; an older one's is looked at again.
			if !waitedForSweep {
				_ = s.settle(end)
			}
			end.mu.Lock()
			defer end.mu.Unlock()
			return end.unswept, end.err
		}
	}
}

func (s *Sessions) logf(format string, args ...any) {
	if s.Log != nil {
		s.Log.Printf(format, args...)
	}
}

// running is a desktop session's adapter: its stdio, and the end of its process group.
type running struct {
	command *exec.Cmd
	stdin   *os.File
	stdout  *os.File
	done    chan struct{}
	waitErr error
	close   sync.Once
}

// launch starts the adapter in a process group of its own, on pipes of the agent's (an exec
// pipe would be closed by Wait under a reader still reading); leave runs once it has ended.
func launch(session Session, leave func()) (*running, error) {
	var pipes []*os.File
	closeAll := func() {
		for _, pipe := range pipes {
			pipe.Close()
		}
	}
	for range 3 {
		read, write, err := os.Pipe()
		if err != nil {
			closeAll()
			return nil, err
		}
		pipes = append(pipes, read, write)
	}
	inputRead, inputWrite, outputRead, outputWrite, errorRead, errorWrite := pipes[0], pipes[1], pipes[2], pipes[3], pipes[4], pipes[5]
	command := exec.Command(session.Adapter[0], session.Adapter[1:]...)
	command.Dir, command.Env = session.Dir, session.Env
	command.Stdin, command.Stdout, command.Stderr = inputRead, outputWrite, errorWrite
	command.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	err := command.Start()
	inputRead.Close()
	outputWrite.Close()
	errorWrite.Close()
	if err != nil {
		inputWrite.Close()
		outputRead.Close()
		errorRead.Close()
		return nil, fmt.Errorf("the desktop session's adapter did not start: %w", err)
	}
	stderr := session.Stderr
	if stderr == nil {
		stderr = io.Discard
	}
	drained := make(chan struct{})
	go func() {
		// A read error is the pipe closed past the grace: what was read is kept.
		_, _ = io.Copy(stderr, errorRead)
		close(drained)
	}()
	process := &running{command: command, stdin: inputWrite, stdout: outputRead, done: make(chan struct{})}
	go func() {
		process.waitErr = command.Wait()
		// What the adapter started (its driver's server) ends with it: the group's number is still
		// the group's while any of them lives.
		_ = syscall.Kill(-command.Process.Pid, syscall.SIGKILL)
		select {
		case <-drained:
		case <-time.After(stderrDrainGrace):
		}
		errorRead.Close()
		<-drained
		close(process.done)
		leave()
	}()
	return process, nil
}

// Read reads the adapter's stdout; it ends once the adapter and everything it started have
// closed it.
func (r *running) Read(p []byte) (int, error) { return r.stdout.Read(p) }

// Write writes the adapter's stdin.
func (r *running) Write(p []byte) (int, error) { return r.stdin.Write(p) }

// Wait waits for the adapter to end on its own.
func (r *running) Wait() error {
	<-r.done
	return r.waitErr
}

// Close ends the session: the adapter's input closes, which ends a protocol session, and the
// adapter has a grace to end; then its group gets TERM, and KILL after another grace. Closing
// again does nothing.
func (r *running) Close() error {
	r.close.Do(func() {
		r.stdin.Close()
		pgid := r.command.Process.Pid
		for _, signal := range []syscall.Signal{syscall.SIGTERM, syscall.SIGKILL} {
			select {
			case <-r.done:
			case <-time.After(sessionStopGrace):
				_ = syscall.Kill(-pgid, signal)
			}
		}
		<-r.done
		r.stdout.Close()
	})
	return nil
}
