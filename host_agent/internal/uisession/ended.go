package uisession

import (
	"encoding/json"
	"errors"
	"fmt"
	"os/exec"
	"strings"
	"sync"
	"syscall"
)

// EndedMethod is the notification the relay sends on the session's stream when the adapter ended on
// its own, as its last line: params {status, stderr}, how the adapter's process ended and the last
// of what it wrote on stderr. The runner's session (SymphonyElixir.UiDriver.Session) says both
// when the stream then closes, so an adapter that dies (at hello or later) is never a bare "closed
// its stream".
const EndedMethod = "$/ended"

// MaxStderrBytes is how much of an adapter's stderr a session keeps: its last bytes.
const MaxStderrBytes = 8 << 10

// Ended is how an adapter ended: what its process came to (Status), the last of its stderr, and
// whether the runner's side of its input had ended before its output did (InputEnded: the runner
// closed the session, or the relay could not write to the adapter's stdin). An agent older than
// InputEnded leaves it out, and the runner then says nothing of it.
type Ended struct {
	Status     string `json:"status"`
	Stderr     string `json:"stderr"`
	InputEnded *bool  `json:"input_ended,omitempty"`
}

// endedLine is the EndedMethod notification for ended, newline included. It starts with a newline
// too: an adapter that died mid-line leaves an unfinished line, which must not swallow this one.
func endedLine(ended Ended) []byte {
	// Two strings always marshal.
	params, _ := json.Marshal(ended)
	return []byte("\n" + `{"jsonrpc":"2.0","method":"` + EndedMethod + `","params":` + string(params) + "}\n")
}

// ExitStatus describes what Wait answered for an adapter's process: its exit status, the signal
// that killed it, or why it could not be waited for. exec.ErrWaitDelay is a clean exit whose
// stderr something it started kept open past the command's WaitDelay.
func ExitStatus(err error) string {
	if err == nil {
		return "exited with status 0"
	}
	if errors.Is(err, exec.ErrWaitDelay) {
		return "exited with status 0 (a process it started kept its stderr open)"
	}
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		if status, ok := exit.Sys().(syscall.WaitStatus); ok && status.Signaled() {
			return fmt.Sprintf("was killed by signal %d (%s)", int(status.Signal()), status.Signal())
		}
		return fmt.Sprintf("exited with status %d", exit.ExitCode())
	}
	return "ended: " + err.Error()
}

// Tail is a writer that keeps the last MaxBytes bytes written to it (MaxStderrBytes when unset), an
// adapter's stderr: all of it is read, so the adapter never blocks on a full pipe, and only the end
// is kept.
type Tail struct {
	MaxBytes int

	mu   sync.Mutex
	kept []byte
	cut  bool
}

// Write keeps the end of what was written.
func (t *Tail) Write(p []byte) (int, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	maxBytes := t.MaxBytes
	if maxBytes <= 0 {
		maxBytes = MaxStderrBytes
	}
	t.kept = append(t.kept, p...)
	if over := len(t.kept) - maxBytes; over > 0 {
		t.kept = append([]byte(nil), t.kept[over:]...)
		t.cut = true
	}
	return len(p), nil
}

// String is what was kept, trimmed, marked when its start was cut.
func (t *Tail) String() string {
	t.mu.Lock()
	defer t.mu.Unlock()
	text := strings.TrimSpace(string(t.kept))
	if t.cut && text != "" {
		return "…" + text
	}
	return text
}
