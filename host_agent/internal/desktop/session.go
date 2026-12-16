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
	"sync"
	"sync/atomic"
	"syscall"
	"time"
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
	Open    func() (close func(), err error)
	Stderr  io.Writer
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
	// Processes lists User's processes (UserProcesses). When set, a pass ends every one outside
	// the login session when it takes the desktop and when it gives it back (sweep). Signal sends
	// them a signal; syscall.Kill when unset. LeftoverGrace is how long they have between TERM and
	// KILL; 2 s when unset.
	Processes     func(ctx context.Context) ([]Process, error)
	Signal        func(pid int, signal syscall.Signal) error
	LeftoverGrace time.Duration
	// Log, when set, says why the desktop stays held after a pass, and when it is given back.
	Log *log.Logger

	mu     sync.Mutex
	passes map[string]*passHold
	// ends is the last end of each pass, until AwaitEnd answers it.
	ends map[string]*passEnd
	// unnamed numbers the sessions that name no pass, each its own.
	unnamed atomic.Int64
}

// passHold is one pass's hold on the desktop lock: taken by its first session, kept while any of
// its sessions lives or waits.
type passHold struct {
	sessions int
	taken    chan struct{}
	left     chan struct{}
	release  func()
	closed   func()
	err      error
}

// passEnd is the end of a pass's hold: done once its leftovers were swept, err what the sweep could
// not end.
type passEnd struct {
	done chan struct{}
	err  error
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
	leave, err := s.hold(ctx, session.Pass, session.Open)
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

// hold joins pass's hold on the desktop lock, taking the lock for a pass that holds none (and
// opening what open opens), and answers how to leave it: the last to leave closes it and gives the
// lock back.
func (s *Sessions) hold(ctx context.Context, pass string, open func() (func(), error)) (leave func(), err error) {
	if pass == "" {
		pass = "\x00" + strconv.FormatInt(s.unnamed.Add(1), 10)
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
		release, err := s.Lock.Take(ctx)
		if err == nil {
			// What an earlier pass left when its agent died is ended here.
			if err = s.sweep(); err != nil {
				release()
				release, err = nil, fmt.Errorf("the desktop is still held: %w", err)
			}
		}
		var closed func()
		if err == nil && open != nil {
			if closed, err = open(); err != nil {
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
		end = &passEnd{done: make(chan struct{})}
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
	if held.closed != nil {
		held.closed()
	}
	if end == nil {
		return
	}
	end.err = s.sweep()
	if end.err == nil {
		held.release()
	} else {
		s.logf("desktop: kept held after pass %s: %v", pass, end.err)
		s.Lock.Block(end.err)
		go s.releaseOnceSwept(held.release)
	}
	close(end.done)
}

// releaseOnceSwept sweeps until nothing is left, then gives the lock back.
func (s *Sessions) releaseOnceSwept(release func()) {
	for {
		time.Sleep(sweepAgainEvery)
		err := s.sweep()
		if err == nil {
			break
		}
		s.Lock.Block(err)
	}
	s.logf("desktop: nothing holds it any more: it is given back")
	release()
	s.Lock.Unblock()
}

// AwaitEnd waits until every session of pass has ended and its leftovers were swept, and answers
// whether they were (swept is false for a pass that held no desktop, and without Processes) and what
// the sweep could not end: nil when the desktop was given back.
func (s *Sessions) AwaitEnd(ctx context.Context, pass string) (swept bool, err error) {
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
			return false, nil
		}
		select {
		case <-waited:
		case <-ctx.Done():
			return false, fmt.Errorf("its sessions had not ended: %w", ctx.Err())
		}
		if held == nil {
			s.mu.Lock()
			if s.ends[pass] == end {
				delete(s.ends, pass)
			}
			s.mu.Unlock()
			return s.Processes != nil, end.err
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
