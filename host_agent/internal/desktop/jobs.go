//go:build !windows

package desktop

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os/exec"
	"sync"
	"syscall"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// Request is what a runner asks for at POST /run/desktop: the command, the folder it runs in, how
// long it may run once it holds the desktop, in seconds.
type Request struct {
	Argv    []string `json:"argv"`
	Cwd     string   `json:"cwd"`
	Timeout int      `json:"timeout"`
}

// TimeoutDuration is the request's timeout.
func (r Request) TimeoutDuration() time.Duration { return time.Duration(r.Timeout) * time.Second }

// Result is what a desktop job answers: the tail of its output (standard output and error
// together), its exit status (124 when it ran past its timeout, 128 + the signal when one ended it).
type Result struct {
	Output   string `json:"output"`
	Status   int    `json:"status"`
	TimedOut bool   `json:"timed_out,omitempty"`
}

// Job is a command as the host runs it: already wrapped to run as the desktop user
// (sandbox/macuser), in Dir, with Env as its whole environment.
type Job struct {
	// Turn says whose job it is (Lock.Turns).
	Turn    manifest.DesktopTurn
	Argv    []string
	Dir     string
	Env     []string
	Timeout time.Duration
	// Wait, when set, is the longest the job waits for the desktop: ErrBusy past it.
	Wait time.Duration
	// Output, when set, is where the job's output goes as it comes, in the Result's place.
	Output io.Writer
	// Build, when set, runs first, in Dir with BuildEnv, before the job waits for the desktop lock:
	// the part of the job that needs no desktop (an end-to-end test's build), so it never holds the lock
	// while it builds. Its output comes back before the command's. A build that fails or runs past
	// the timeout is the job's result, and the command does not run; the command gets what is left
	// of the timeout.
	Build    []string
	BuildEnv []string
	// Built, when set, runs once the build succeeded, before the job waits for the lock, and
	// answers the command in Argv's place (Argv with what only the build made: an end-to-end test's run
	// file). Its error ends the job, failed (status 1) with the error at the end of its output: the
	// build passed and made nothing to run.
	Built func(argv []string) ([]string, error)
	// Sweep, when set, ends what the desktop user still runs once the job holds the lock, before it
	// opens anything (Sessions.SweepForJob): a job it fails does not run. What it answers runs when the
	// command has ended, before the lock is given back.
	Sweep func() (ended func(), err error)
	// Open, when set, runs once the job holds the desktop lock, before the command: it opens what
	// the job may reach (the sandbox's home, to the desktop user) and answers how to close it
	// again, which runs when the command has ended, before the lock is given back. A job it fails
	// does not run.
	Open func() (close func(), err error)
	// Home, when set, takes what the job must hold alone besides the desktop (its sandbox's home), before the job
	// waits for the desktop lock, waiting as long as for the lock (Wait), so a home another job of its own still holds
	// keeps no one else from the desktop. Its note, when there is one, opens the job's output. The function it answers
	// runs once the job is over, the lock given back and Run answered, whether the job ran or not: it gives back
	// what Home took, after what needs no desktop (the home handed back to its user).
	Home HomeHold
}

// HomeHold takes a home for a desktop job or a QA pass (Job.Home, Session.Home), waiting until ctx ends, and answers
// what runs once the job or pass is over and the lock given back, and a note for the job's output ("" for none).
type HomeHold func(ctx context.Context) (after func(), note string, err error)

// The defaults of Jobs.
const (
	DefaultMaxTimeout = time.Hour
	DefaultMaxOutput  = 1 << 20
	timedOutStatus    = 124
)

var (
	// stopGrace is how long a stopped job's group has between TERM and KILL.
	stopGrace = 5 * time.Second
	// signalGroup sends a signal to a job's process group.
	signalGroup = func(pgid int, signal syscall.Signal) { _ = syscall.Kill(-pgid, signal) }
)

// Jobs runs desktop jobs, one at a time on the host under Lock.
type Jobs struct {
	Lock *Lock
	// MaxTimeout is the most a job may run, whatever it asks.
	MaxTimeout time.Duration
	// MaxOutput is how much of a job's output, its end, comes back.
	MaxOutput int
	// after counts what the jobs run once they answered (Job.Home).
	after sync.WaitGroup
}

// Drain waits for what the jobs run once they answered (Job.Home): the hand-backs of their homes.
func (j *Jobs) Drain() { j.after.Wait() }

// ErrBusy is a job whose Wait was over before the desktop was free.
var ErrBusy = errors.New("the desktop was not free in time")

// Run runs job's build, if any, then waits for the desktop lock until ctx ends and runs job's
// command holding it. Build and command together run at most the job's timeout (the wait for the
// lock aside): past it the running one's process group is stopped. An error says the job did not
// run.
func (j *Jobs) Run(ctx context.Context, job Job) (Result, error) {
	if len(job.Argv) == 0 {
		return Result{}, errors.New("a desktop job needs a command")
	}
	timeout := job.Timeout
	if most := j.maxTimeout(); timeout <= 0 || timeout > most {
		timeout = most
	}
	output := &tail{most: j.maxOutput()}
	if len(job.Build) > 0 {
		started := time.Now()
		result, err := run(ctx, job.Build, job.Dir, job.BuildEnv, timeout, output)
		if err != nil || result.Status != 0 {
			result.Output = output.String()
			return result, err
		}
		if timeout -= time.Since(started); timeout <= 0 {
			return Result{Output: output.String(), Status: timedOutStatus, TimedOut: true}, nil
		}
	}
	if job.Built != nil {
		argv, err := job.Built(job.Argv)
		if err != nil {
			fmt.Fprintf(output, "\nthe build made nothing to run: %v\n", err)
			return Result{Output: output.String(), Status: 1}, nil
		}
		job.Argv = argv
	}
	waiting, waited := ctx, func() {}
	if job.Wait > 0 {
		waiting, waited = context.WithTimeout(ctx, job.Wait)
	}
	busy := func(err error) error {
		waited()
		if errors.Is(err, context.DeadlineExceeded) && ctx.Err() == nil {
			return ErrBusy
		}
		return err
	}
	if job.Home != nil {
		after, note, err := job.Home(waiting)
		if err != nil {
			return Result{}, busy(err)
		}
		// Deferred before the lock's release, so it runs after it; on its own, so Run answers first.
		j.after.Add(1)
		defer func() {
			go func() {
				defer j.after.Done()
				after()
			}()
		}()
		if note != "" {
			if job.Output != nil {
				fmt.Fprintln(job.Output, note)
			} else {
				fmt.Fprintln(output, note)
			}
		}
	}
	release, err := j.Lock.Take(waiting, job.Turn)
	if err != nil {
		return Result{}, busy(err)
	}
	waited()
	defer release()
	if job.Sweep != nil {
		ended, err := job.Sweep()
		if err != nil {
			return Result{}, err
		}
		defer ended()
	}
	if job.Open != nil {
		close, err := job.Open()
		if err != nil {
			return Result{}, fmt.Errorf("the desktop job's folders could not be opened to it: %w", err)
		}
		defer close()
	}
	if job.Output != nil {
		return run(ctx, job.Argv, job.Dir, job.Env, timeout, job.Output)
	}
	result, err := run(ctx, job.Argv, job.Dir, job.Env, timeout, output)
	result.Output = output.String()
	return result, err
}

// run runs argv in dir with env, at most timeout, its output into output, and answers its result
// (124 past its timeout, 128 + the signal when one ended it). An error says it did not run.
func run(ctx context.Context, argv []string, dir string, env []string, timeout time.Duration, output io.Writer) (Result, error) {
	runContext, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	command := exec.CommandContext(runContext, argv[0], argv[1:]...)
	command.Dir, command.Env = dir, env
	command.Stdout, command.Stderr = output, output
	command.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	// The KILL waits for the grace, and is not sent once Wait returned: the group's number may be
	// another's by then.
	waited := make(chan struct{})
	command.Cancel = func() error {
		signal, grace, pgid := signalGroup, stopGrace, command.Process.Pid
		signal(pgid, syscall.SIGTERM)
		go func() {
			select {
			case <-time.After(grace):
				signal(pgid, syscall.SIGKILL)
			case <-waited:
			}
		}()
		return nil
	}
	command.WaitDelay = 2 * stopGrace
	if err := command.Start(); err != nil {
		return Result{}, fmt.Errorf("the desktop job did not start: %w", err)
	}
	err := command.Wait()
	close(waited)
	var result Result
	var exit *exec.ExitError
	switch {
	case runContext.Err() != nil && ctx.Err() == nil:
		result.Status, result.TimedOut = timedOutStatus, true
	case err == nil:
	case errors.As(err, &exit):
		result.Status = exit.ExitCode()
		if status, ok := exit.Sys().(syscall.WaitStatus); ok && status.Signaled() {
			result.Status = 128 + int(status.Signal())
		}
	default:
		return result, err
	}
	return result, nil
}

func (j *Jobs) maxTimeout() time.Duration {
	if j.MaxTimeout > 0 {
		return j.MaxTimeout
	}
	return DefaultMaxTimeout
}

func (j *Jobs) maxOutput() int {
	if j.MaxOutput > 0 {
		return j.MaxOutput
	}
	return DefaultMaxOutput
}

// Prepare turns a runner's request into the job the host runs, or refuses it.
type Prepare func(Request) (Job, error)

// Handler serves POST /run/desktop: the request, made a job by prepare, run by jobs, answers its
// result. A request without a command or a timeout, or one prepare refuses, is refused (422).
func Handler(jobs *Jobs, prepare Prepare) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/run/desktop", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.Header().Set("Allow", http.MethodPost)
			answer(w, http.StatusMethodNotAllowed, map[string]string{"error": "POST only"})
			return
		}
		var request Request
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&request); err != nil {
			answer(w, http.StatusBadRequest, map[string]string{"error": "the request is not JSON"})
			return
		}
		if len(request.Argv) == 0 || request.Timeout <= 0 {
			answer(w, http.StatusUnprocessableEntity, map[string]string{"error": "a desktop job needs argv and a timeout"})
			return
		}
		job, err := prepare(request)
		if err != nil {
			answer(w, http.StatusUnprocessableEntity, map[string]string{"error": err.Error()})
			return
		}
		result, err := jobs.Run(r.Context(), job)
		if err != nil {
			answer(w, http.StatusServiceUnavailable, map[string]string{"error": err.Error()})
			return
		}
		answer(w, http.StatusOK, result)
	})
	return mux
}

func answer(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body)
}

// tail keeps the last most bytes written to it.
type tail struct {
	mu   sync.Mutex
	most int
	data []byte
}

func (t *tail) Write(p []byte) (int, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.data = append(t.data, p...)
	if extra := len(t.data) - t.most; extra > 0 {
		t.data = append(t.data[:0], t.data[extra:]...)
	}
	return len(p), nil
}

func (t *tail) String() string {
	t.mu.Lock()
	defer t.mu.Unlock()
	return string(t.data)
}
