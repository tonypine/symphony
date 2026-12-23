//go:build !windows

package uisession

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"log"
	"os/exec"
	"strings"
	"testing"
	"time"
)

func TestATailKeepsTheEndOfWhatWasWrittenAndMarksTheCut(t *testing.T) {
	tail := &Tail{MaxBytes: 8}
	if _, err := io.WriteString(tail, "  first\n"); err != nil {
		t.Fatal(err)
	}
	if got := tail.String(); got != "first" {
		t.Fatalf("%q", got)
	}
	written, err := io.WriteString(tail, "second line\n")
	if err != nil || written != len("second line\n") {
		t.Fatalf("%d %v", written, err)
	}
	if got := tail.String(); got != "…nd line" {
		t.Fatalf("%q", got)
	}
	if got := (&Tail{}).String(); got != "" {
		t.Fatalf("an empty tail: %q", got)
	}
	unbounded := &Tail{}
	_, _ = unbounded.Write(bytes.Repeat([]byte("x"), MaxStderrBytes+10))
	if got := unbounded.String(); got != "…"+strings.Repeat("x", MaxStderrBytes) {
		t.Fatalf("kept %d bytes", len(got))
	}
}

func TestExitStatusSaysHowTheProcessEnded(t *testing.T) {
	for _, test := range []struct {
		script string
		want   string
	}{
		{"exit 0", "exited with status 0"},
		{"exit 3", "exited with status 3"},
		{"kill -TERM $$", "was killed by signal 15 (terminated)"},
	} {
		if got := ExitStatus(exec.Command("/bin/sh", "-c", test.script).Run()); got != test.want {
			t.Fatalf("%s: %q, want %q", test.script, got, test.want)
		}
	}
	if got := ExitStatus(errors.New("no child")); got != "ended: no child" {
		t.Fatalf("%q", got)
	}
	// A clean exit whose stderr a process it started (a short sleep, gone a second later) kept open
	// past WaitDelay.
	command := exec.Command("/bin/sh", "-c", "sleep 1 >&2 & exit 0")
	command.Stderr = &Tail{}
	command.WaitDelay = 50 * time.Millisecond
	if got := ExitStatus(command.Run()); got != "exited with status 0 (a process it started kept its stderr open)" {
		t.Fatalf("%q", got)
	}
}

func TestTheEndedLineIsAJSONRPCNotificationOnALineOfItsOwn(t *testing.T) {
	line := endedLine(Ended{Status: "exited with status 1", Stderr: "Error: EACCES \"quoted\"\nsecond"})
	if !bytes.HasPrefix(line, []byte("\n")) || !bytes.HasSuffix(line, []byte("}\n")) || bytes.Count(line, []byte("\n")) != 2 {
		t.Fatalf("%q", line)
	}
	var notification struct {
		JSONRPC string `json:"jsonrpc"`
		Method  string `json:"method"`
		Params  Ended  `json:"params"`
	}
	if err := json.Unmarshal(bytes.TrimSpace(line), &notification); err != nil {
		t.Fatal(err)
	}
	if notification.JSONRPC != "2.0" || notification.Method != EndedMethod ||
		notification.Params != (Ended{Status: "exited with status 1", Stderr: "Error: EACCES \"quoted\"\nsecond"}) {
		t.Fatalf("%+v", notification)
	}
}

// childLauncher starts a real child process as the adapter: script, run by /bin/sh.
type childLauncher struct{ script string }

func (l childLauncher) Launch(context.Context, string, Request) (Process, error) {
	command := exec.Command("/bin/sh", "-c", l.script)
	stdout, err := NewAdapterOutput(command)
	if err != nil {
		return nil, err
	}
	stdin, err := command.StdinPipe()
	if err != nil {
		stdout.Started(err)
		return nil, err
	}
	stderr := &Tail{}
	command.Stderr = stderr
	err = command.Start()
	stdout.Started(err)
	if err != nil {
		return nil, err
	}
	child := &childProcess{command: command, stdin: stdin, stdout: stdout.Reader(), stderr: stderr, done: make(chan struct{})}
	go func() {
		child.waitErr = command.Wait()
		stdout.Ended()
		close(child.done)
	}()
	return child, nil
}

type childProcess struct {
	command *exec.Cmd
	stdin   io.WriteCloser
	stdout  io.Reader
	stderr  *Tail
	done    chan struct{}
	waitErr error
}

func (p *childProcess) Stdin() io.WriteCloser { return p.stdin }
func (p *childProcess) Stdout() io.Reader     { return p.stdout }
func (p *childProcess) Wait() error           { <-p.done; return p.waitErr }
func (p *childProcess) Stderr() string        { return p.stderr.String() }

func (p *childProcess) Stop() error {
	_ = p.stdin.Close()
	_ = p.command.Process.Kill()
	<-p.done
	return nil
}

func TestAnAdapterThatDiesAtItsStartSendsItsExitStatusAndStderrBeforeTheStreamCloses(t *testing.T) {
	var logged bytes.Buffer
	launcher := childLauncher{script: `echo "Error: EACCES: permission denied, mkdir '/evidence/adapter-logs'" >&2; exit 1`}
	server := &Server{Fetcher: &fakeFetcher{}, Launcher: launcher, Log: log.New(&logged, "", 0)}
	socket := listen(t, server)

	connection, reader, status := open(t, socket, `{"adapter":"macos-appium","tree":"`+tree+`","pass_id":"qa-1"}`)
	defer connection.Close()
	if status != "HTTP/1.1 101 Switching Protocols" {
		t.Fatalf("status = %q", status)
	}
	skipHeaders(t, reader)
	rest, err := io.ReadAll(reader)
	if err != nil {
		t.Fatal(err)
	}
	want := "\n" + `{"jsonrpc":"2.0","method":"$/ended","params":{"status":"exited with status 1","stderr":"Error: EACCES: permission denied, mkdir '/evidence/adapter-logs'","input_ended":false}}` + "\n"
	if string(rest) != want {
		t.Fatalf("rest = %q\nwant %q", rest, want)
	}
	server.Wait()
	if !strings.Contains(logged.String(), "for pass qa-1 ended after") ||
		!strings.Contains(logged.String(), "the adapter ended the session; it exited with status 1; stderr: Error: EACCES: permission denied") {
		t.Fatalf("log: %s", logged.String())
	}
}

// An adapter that ended while a process it started still holds its stdout ends its session all the
// same: its last line, then how it ended, once the read end's grace is over.
func TestAnAdapterWhoseChildHoldsItsStdoutStillSendsHowItEnded(t *testing.T) {
	defer func(previous time.Duration) { OutputDrainGrace = previous }(OutputDrainGrace)
	OutputDrainGrace = 100 * time.Millisecond
	launcher := childLauncher{script: `sleep 5 2>/dev/null & echo last; echo bye >&2`}
	server := &Server{Fetcher: &fakeFetcher{}, Launcher: launcher, Log: log.New(io.Discard, "", 0)}
	socket := listen(t, server)

	connection, reader, _ := open(t, socket, `{"adapter":"macos-appium","tree":"`+tree+`","pass_id":"qa-1"}`)
	defer connection.Close()
	skipHeaders(t, reader)
	rest, err := io.ReadAll(reader)
	if err != nil {
		t.Fatal(err)
	}
	want := "last\n\n" + `{"jsonrpc":"2.0","method":"$/ended","params":{"status":"exited with status 0","stderr":"bye","input_ended":false}}` + "\n"
	if string(rest) != want {
		t.Fatalf("rest = %q\nwant %q", rest, want)
	}
	server.Wait()
}

func TestASessionTheRunnerClosesSendsNoEndedLineAndLogsHowTheAdapterEnded(t *testing.T) {
	var logged bytes.Buffer
	// Its input closed, the adapter keeps running, so the relay's stop is what ends it (a SIGKILL),
	// not the end of its input racing that stop.
	launcher := childLauncher{script: `echo starting >&2; while read -r line; do echo "echo: $line"; done; exec sleep 30`}
	server := &Server{Fetcher: &fakeFetcher{}, Launcher: launcher, Log: log.New(&logged, "", 0)}
	socket := listen(t, server)

	connection, reader, _ := open(t, socket, `{"adapter":"macos-appium","tree":"`+tree+`","pass_id":"qa-1"}`)
	skipHeaders(t, reader)
	if _, err := io.WriteString(connection, "hello\n"); err != nil {
		t.Fatal(err)
	}
	if line, err := reader.ReadString('\n'); err != nil || line != "echo: hello\n" {
		t.Fatalf("%q %v", line, err)
	}
	connection.Close()
	server.Wait()
	if !strings.Contains(logged.String(), "the runner closed the session; it was killed by signal 9 (killed); stderr: starting") {
		t.Fatalf("log: %s", logged.String())
	}
}

// An adapter whose stdin ended on its side (closed while the runner still writes) ends the session:
// the runner is told how it ended, and that its input had ended first.
func TestAnAdapterWhoseInputEndedFirstSaysSoInHowItEnded(t *testing.T) {
	var logged bytes.Buffer
	launcher := childLauncher{script: `exec 0<&-; echo "input closed" >&2; echo ready; exec sleep 30`}
	server := &Server{Fetcher: &fakeFetcher{}, Launcher: launcher, Log: log.New(&logged, "", 0)}
	socket := listen(t, server)

	connection, reader, _ := open(t, socket, `{"adapter":"web-playwright","tree":"`+tree+`","pass_id":"qa-1"}`)
	defer connection.Close()
	skipHeaders(t, reader)
	if line, err := reader.ReadString('\n'); err != nil || line != "ready\n" {
		t.Fatalf("%q %v", line, err)
	}
	if _, err := io.WriteString(connection, `{"jsonrpc":"2.0","id":2,"method":"status"}`+"\n"); err != nil {
		t.Fatal(err)
	}
	rest, err := io.ReadAll(reader)
	if err != nil {
		t.Fatal(err)
	}
	want := "\n" + `{"jsonrpc":"2.0","method":"$/ended","params":{"status":"was killed by signal 9 (killed)","stderr":"input closed","input_ended":true}}` + "\n"
	if string(rest) != want {
		t.Fatalf("rest = %q\nwant %q", rest, want)
	}
	server.Wait()
	if !strings.Contains(logged.String(), "the adapter ended the session") || !strings.Contains(logged.String(), "writing to the adapter's stdin") {
		t.Fatalf("log: %s", logged.String())
	}
}

func TestAnEndedLineWithoutInputEndedIsAnOlderAgentsAndReadsAsUnknown(t *testing.T) {
	var ended Ended
	if err := json.Unmarshal([]byte(`{"status":"exited with status 0","stderr":""}`), &ended); err != nil || ended.InputEnded != nil {
		t.Fatalf("%+v %v", ended, err)
	}
	if line := string(endedLine(Ended{Status: "exited with status 0"})); strings.Contains(line, "input_ended") {
		t.Fatalf("an unset InputEnded is written: %q", line)
	}
}
