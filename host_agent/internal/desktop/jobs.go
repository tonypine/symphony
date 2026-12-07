//go:build !windows

package desktop

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os/exec"
	"sync"
	"syscall"
	"time"
)

// Request is what a runner asks for at POST /run/desktop: the command, the folder it runs in and
// how long it may run once it holds the desktop, in seconds.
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

// Job is a command as the host runs it: already wrapped to run as the desktop user under the
// sandbox's profile (sandbox/macuser), in Dir, with Env as its whole environment.
type Job struct {
	Argv    []string
	Dir     string
	Env     []string
	Timeout time.Duration
	// Open, when set, runs once the job holds the desktop lock, before the command: it opens what
	// the job may reach (the sandbox's home, to the desktop user) and answers how to close it
	// again, which runs when the command has ended, before the lock is given back. A job it fails
	// does not run.
	Open func() (close func(), err error)
}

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
}

// Run waits for the desktop lock until ctx ends, then runs job holding it, at most its timeout:
// past it the job's process group is stopped. An error says the job did not run.
func (j *Jobs) Run(ctx context.Context, job Job) (Result, error) {
	if len(job.Argv) == 0 {
		return Result{}, errors.New("a desktop job needs a command")
	}
	release, err := j.Lock.Take(ctx)
	if err != nil {
		return Result{}, err
	}
	defer release()
	if job.Open != nil {
		close, err := job.Open()
		if err != nil {
			return Result{}, fmt.Errorf("the desktop job's folders could not be opened to it: %w", err)
		}
		defer close()
	}

	timeout := job.Timeout
	if most := j.maxTimeout(); timeout <= 0 || timeout > most {
		timeout = most
	}
	runContext, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	command := exec.CommandContext(runContext, job.Argv[0], job.Argv[1:]...)
	command.Dir, command.Env = job.Dir, job.Env
	output := &tail{most: j.maxOutput()}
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
	err = command.Wait()
	close(waited)
	result := Result{Output: output.String()}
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
