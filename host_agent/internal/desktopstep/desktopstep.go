// Package desktopstep is how a GitHub job runs a command at its VM's desktop: `symphony-desktop-step -- <command>` (Run)
// asks the agent on the job's own socket (Handler), which runs the command as the desktop's user once it is the job's turn.
// What the command prints comes back as it prints it, and the step ends with its status.
package desktopstep

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Program is the command's name in a job, Subcommand the agent's own that it is, SocketVariable what says where to ask.
const (
	Program        = "symphony-desktop-step"
	Subcommand     = "desktop-step"
	SocketVariable = "SYMPHONY_DESKTOP_SOCKET"
)

// Path is where the agent is asked: POST a Request. The answer switches the connection (101) to lines of JSON, each an
// event. Closing the connection, in the wait or after, ends the command.
const Path = "/run/desktop-step"

const upgrade = "symphony-desktop-step"

// The statuses of a step whose command did not end by itself, scripts/ci/desktop-lock.sh's.
const (
	busyStatus     = 75
	timedOutStatus = 124
	refusedStatus  = 1
	usageStatus    = 2
)

// Request is a command, the folder it runs in, all of the job's environment it gets, how long it may wait for its turn, and
// how long it may run then.
type Request struct {
	Argv         []string          `json:"argv"`
	Dir          string            `json:"dir"`
	Environment  map[string]string `json:"environment"`
	WaitSeconds  float64           `json:"wait_seconds"`
	LimitSeconds float64           `json:"limit_seconds"`
}

// Wait and Limit are its times.
func (r Request) Wait() time.Duration  { return time.Duration(r.WaitSeconds * float64(time.Second)) }
func (r Request) Limit() time.Duration { return time.Duration(r.LimitSeconds * float64(time.Second)) }

// mostSeconds is the longest a step may wait for its turn, and the longest it may run then.
const mostSeconds = 60 * 60

// event is one of: its turn came, what the command printed, how it ended, why it did not run.
type event struct {
	Turn    bool   `json:"turn,omitempty"`
	Output  []byte `json:"output,omitempty"`
	Status  *int   `json:"status,omitempty"`
	Busy    bool   `json:"busy,omitempty"`
	Refused string `json:"refused,omitempty"`
}

// ErrBusy is a Runner's for a desktop that was not free within the request's wait.
var ErrBusy = errors.New("the desktop was not free in time")

// Runner runs a request's command at the desktop, its output into output, and answers its status: turned is told that its
// turn came. An error says it did not run.
type Runner func(ctx context.Context, request Request, turned func(), output io.Writer) (status int, err error)

// Handler answers Path with run.
func Handler(run Runner) http.Handler {
	return http.HandlerFunc(func(writer http.ResponseWriter, asked *http.Request) {
		if asked.Method != http.MethodPost || asked.URL.Path != Path {
			http.Error(writer, "a desktop step is asked for with POST "+Path, http.StatusNotFound)
			return
		}
		var request Request
		if err := json.NewDecoder(http.MaxBytesReader(writer, asked.Body, 1<<20)).Decode(&request); err != nil {
			http.Error(writer, "the request is not JSON: "+err.Error(), http.StatusBadRequest)
			return
		}
		if len(request.Argv) == 0 || request.WaitSeconds <= 0 || request.LimitSeconds <= 0 {
			http.Error(writer, "a desktop step needs a command and its times", http.StatusBadRequest)
			return
		}
		// As the program's own options: a job may talk to the socket itself, and a step past them would hold the desktop
		// against every other job.
		if request.WaitSeconds > mostSeconds || request.LimitSeconds > mostSeconds {
			http.Error(writer, "a desktop step waits and runs 60 minutes at most", http.StatusBadRequest)
			return
		}
		hijacker, ok := writer.(http.Hijacker)
		if !ok {
			http.Error(writer, "this connection cannot carry a desktop step", http.StatusInternalServerError)
			return
		}
		connection, buffered, err := hijacker.Hijack()
		if err != nil {
			return
		}
		defer connection.Close()
		if _, err := io.WriteString(connection, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: "+upgrade+"\r\nConnection: Upgrade\r\n\r\n"); err != nil {
			return
		}
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		go func() {
			defer cancel()
			_, _ = io.Copy(io.Discard, buffered)
		}()
		told := &events{to: json.NewEncoder(connection)}
		status, err := run(ctx, request, func() { _ = told.tell(event{Turn: true}) }, told)
		switch {
		case errors.Is(err, ErrBusy):
			_ = told.tell(event{Busy: true})
		case err != nil:
			_ = told.tell(event{Refused: err.Error()})
		default:
			_ = told.tell(event{Status: &status})
		}
	})
}

// events writes lines to the connection; what is written to it is the command's output.
type events struct {
	mu sync.Mutex
	to *json.Encoder
}

func (e *events) tell(event event) error {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.to.Encode(event)
}

func (e *events) Write(output []byte) (int, error) {
	if len(output) == 0 {
		return 0, nil
	}
	if err := e.tell(event{Output: output}); err != nil {
		return 0, err
	}
	return len(output), nil
}

const usage = "usage: " + Program + " [--wait <minutes>] [--limit <minutes>] [--env <NAME>]... -- <command> [arguments...]"

// alwaysNamed are the variables every command gets: where its tools are.
var alwaysNamed = []string{"PATH", "DEVELOPER_DIR"}

// noticeEvery is how often a step that waits says so.
var noticeEvery = 30 * time.Second

// Run is the command: what it prints goes to output and the answer is its status.
func Run(args []string, output, notices io.Writer) int {
	request, err := read(args, os.Getenv)
	if err != nil {
		fmt.Fprintf(notices, "%s: %v\n%s\n", Program, err, usage)
		return usageStatus
	}
	status, err := ask(os.Getenv(SocketVariable), request, output, notices)
	if err != nil {
		fmt.Fprintf(notices, "%s: %v\n", Program, err)
	}
	return status
}

func read(args []string, variable func(string) string) (Request, error) {
	request := Request{WaitSeconds: 15 * 60, LimitSeconds: 10 * 60, Environment: map[string]string{}}
	names := alwaysNamed
	for len(args) > 0 && args[0] != "--" {
		option := args[0]
		if len(args) < 2 {
			return request, fmt.Errorf("%s needs a value", option)
		}
		value := args[1]
		args = args[2:]
		switch option {
		case "--env":
			names = append(names[:len(names):len(names)], value)
		case "--wait", "--limit":
			minutes, err := strconv.ParseFloat(value, 64)
			if err != nil || !(minutes > 0 && minutes*60 <= mostSeconds) {
				return request, fmt.Errorf("%s needs a number of minutes, 60 at most", option)
			}
			if option == "--wait" {
				request.WaitSeconds = minutes * 60
			} else {
				request.LimitSeconds = minutes * 60
			}
		default:
			return request, fmt.Errorf("unknown option %s", option)
		}
	}
	if len(args) < 2 {
		return request, errors.New("no command given")
	}
	request.Argv = args[1:]
	for _, name := range names {
		if value := variable(name); value != "" {
			request.Environment[name] = value
		}
	}
	dir, err := os.Getwd()
	request.Dir = dir
	return request, err
}

func ask(socket string, request Request, output, notices io.Writer) (int, error) {
	if socket == "" {
		return refusedStatus, errors.New("it runs in a GitHub job on a macOS VM of Symphony's only: " + SocketVariable + " is not set")
	}
	connection, err := net.Dial("unix", socket)
	if err != nil {
		return refusedStatus, fmt.Errorf("the VM's agent does not answer: %w", err)
	}
	defer connection.Close()
	body, err := json.Marshal(request)
	if err != nil {
		return refusedStatus, err
	}
	if _, err := fmt.Fprintf(connection, "POST %s HTTP/1.1\r\nHost: agent\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s", Path, len(body), body); err != nil {
		return refusedStatus, err
	}
	buffered := bufio.NewReader(connection)
	answer, err := http.ReadResponse(buffered, nil)
	if err != nil {
		return refusedStatus, fmt.Errorf("the VM's agent does not answer: %w", err)
	}
	if answer.StatusCode != http.StatusSwitchingProtocols {
		said, _ := io.ReadAll(io.LimitReader(answer.Body, 4096))
		return refusedStatus, errors.New(strings.TrimSpace(string(said)))
	}

	turned := make(chan struct{})
	defer sayItWaits(notices, turned)()
	lines := json.NewDecoder(buffered)
	for {
		var said event
		if err := lines.Decode(&said); err != nil {
			return refusedStatus, fmt.Errorf("the VM's agent stopped in the middle of the step: %w", err)
		}
		switch {
		case said.Turn:
			close(turned)
		case said.Output != nil:
			if _, err := output.Write(said.Output); err != nil {
				return refusedStatus, err
			}
		case said.Busy:
			return busyStatus, fmt.Errorf("the desktop was busy for %s", request.Wait())
		case said.Refused != "":
			return refusedStatus, errors.New(said.Refused)
		case said.Status != nil:
			if *said.Status == timedOutStatus {
				return timedOutStatus, fmt.Errorf("the command was stopped: it may run for %s, or it ended with status %d itself", request.Limit(), timedOutStatus)
			}
			return *said.Status, nil
		}
	}
}

// sayItWaits says on notices that the step waits, until its turn came or the function it answers is called.
func sayItWaits(notices io.Writer, turned <-chan struct{}) (stop func()) {
	stopped, silent := make(chan struct{}), make(chan struct{})
	go func() {
		defer close(silent)
		began, next := time.Now(), min(2*time.Second, noticeEvery)
		for {
			select {
			case <-turned:
				return
			case <-stopped:
				return
			case <-time.After(next):
				fmt.Fprintf(notices, "%s: waiting for the desktop, %s so far\n", Program, time.Since(began).Round(time.Second))
				next = noticeEvery
			}
		}
	}()
	return func() {
		close(stopped)
		<-silent
	}
}
