//go:build !windows

package desktopstep

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"
)

// serve answers a job's socket with run.
func serve(t *testing.T, run Runner) {
	t.Helper()
	folder, err := os.MkdirTemp("", "ds")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(folder) })
	socket := filepath.Join(folder, "s")
	listener, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	server := &http.Server{Handler: Handler(run)}
	go func() { _ = server.Serve(listener) }()
	t.Cleanup(func() { server.Close() })
	t.Setenv(SocketVariable, socket)
}

func TestAStepAsksForItsCommandWithWhatItNamedAndEndsAsItDid(t *testing.T) {
	var asked Request
	serve(t, func(_ context.Context, request Request, turned func(), output io.Writer) (int, error) {
		asked = request
		turned()
		_, _ = io.WriteString(output, "one ")
		_, _ = io.WriteString(output, "")
		_, _ = io.WriteString(output, "two")
		return 5, nil
	})
	t.Setenv("PATH", "/tools")
	t.Setenv("DEVELOPER_DIR", "")
	t.Setenv("SECRET", "kept back")
	t.Setenv("NAMED", "given")
	var output, notices bytes.Buffer
	status := Run([]string{"--wait", "0.5", "--env", "NAMED", "--env", "NOT_SET", "--limit", "2", "--", "make", "-C", "macos"}, &output, &notices)
	dir, _ := os.Getwd()
	want := Request{Argv: []string{"make", "-C", "macos"}, Dir: dir, Environment: map[string]string{"PATH": "/tools", "NAMED": "given"}, WaitSeconds: 30, LimitSeconds: 120}
	if status != 5 || output.String() != "one two" || notices.Len() != 0 || !reflect.DeepEqual(asked, want) {
		t.Fatalf("status %d, output %q, notices %q, asked %+v", status, output.String(), notices.String(), asked)
	}
	if asked.Wait() != 30*time.Second || asked.Limit() != 2*time.Minute {
		t.Fatalf("%s, %s", asked.Wait(), asked.Limit())
	}
}

func TestAStepSaysWhyItsCommandDidNotRunOrWasStopped(t *testing.T) {
	for _, end := range []struct {
		status int
		err    error
		want   int
		says   string
	}{
		{0, ErrBusy, 75, "the desktop was busy for 15m0s"},
		{0, errors.New("someone else is at the desktop"), 1, "someone else is at the desktop"},
		{124, nil, 124, "it may run for 10m0s"},
	} {
		serve(t, func(context.Context, Request, func(), io.Writer) (int, error) { return end.status, end.err })
		var notices bytes.Buffer
		if status := Run([]string{"--", "true"}, io.Discard, &notices); status != end.want || !strings.Contains(notices.String(), end.says) {
			t.Fatalf("status %d, %s", status, notices.String())
		}
	}
}

func TestAStepThatWaitsSaysSoAndItsEndEndsTheCommand(t *testing.T) {
	before := noticeEvery
	noticeEvery = 5 * time.Millisecond
	defer func() { noticeEvery = before }()
	ended := make(chan struct{})
	said := &notices{waits: make(chan struct{})}
	serve(t, func(ctx context.Context, _ Request, turned func(), output io.Writer) (int, error) {
		<-said.waits
		turned()
		_, _ = io.WriteString(output, "running")
		<-ctx.Done()
		close(ended)
		return 0, ctx.Err()
	})
	// What reads the job's output is gone.
	if status := Run([]string{"--", "sleep", "60"}, broken{}, said); status != 1 {
		t.Fatalf("status %d, %s", status, said.text.String())
	}
	select {
	case <-ended:
	case <-time.After(5 * time.Second):
		t.Fatal("the command goes on")
	}
}

// notices keeps what the command says, and closes waits once it says that it waits.
type notices struct {
	text  bytes.Buffer
	waits chan struct{}
	once  sync.Once
}

func (n *notices) Write(text []byte) (int, error) {
	written, err := n.text.Write(text)
	if strings.Contains(n.text.String(), "waiting for the desktop") {
		n.once.Do(func() { close(n.waits) })
	}
	return written, err
}

type broken struct{}

func (broken) Write([]byte) (int, error) { return 0, errors.New("nobody reads") }

func TestAStepThatCannotAskSaysWhatItNeeds(t *testing.T) {
	var notices bytes.Buffer
	for _, args := range [][]string{{}, {"true"}, {"--"}, {"--wait"}, {"--wait", "soon", "--", "true"}, {"--limit", "61", "--", "true"}, {"--user", "root", "--", "true"}} {
		notices.Reset()
		if status := Run(args, io.Discard, &notices); status != 2 || !strings.Contains(notices.String(), "usage: ") {
			t.Fatalf("%v: status %d, %s", args, status, notices.String())
		}
	}
	for socket, says := range map[string]string{"": SocketVariable + " is not set", "/nobody/here": "does not answer"} {
		t.Setenv(SocketVariable, socket)
		notices.Reset()
		if status := Run([]string{"--", "true"}, io.Discard, &notices); status != 1 || !strings.Contains(notices.String(), says) {
			t.Fatalf("status %d, %s", status, notices.String())
		}
	}

	// An agent that stops in the middle, and one that refuses the request.
	serve(t, func(_ context.Context, _ Request, _ func(), output io.Writer) (int, error) {
		output.(*events).to = nil
		panic(http.ErrAbortHandler)
	})
	notices.Reset()
	if status := Run([]string{"--", "true"}, io.Discard, &notices); status != 1 || !strings.Contains(notices.String(), "stopped in the middle") {
		t.Fatalf("status %d, %s", status, notices.String())
	}
	for _, body := range []string{"{", `{"argv":["true"]}`} {
		connection, err := net.Dial("unix", os.Getenv(SocketVariable))
		if err != nil {
			t.Fatal(err)
		}
		fmt.Fprintf(connection, "POST %s HTTP/1.0\r\nContent-Length: %d\r\n\r\n%s", Path, len(body), body)
		said, _ := io.ReadAll(connection)
		connection.Close()
		if !strings.Contains(string(said), "400 Bad Request") {
			t.Fatalf("%s", said)
		}
	}
}

// A job that talks to its socket itself, not through the program, is held to the program's 60 minutes too: the agent says
// why, and runs nothing.
func TestTheAgentRefusesAStepThatAsksForMoreThanAnHour(t *testing.T) {
	ran := false
	serve(t, func(context.Context, Request, func(), io.Writer) (int, error) {
		ran = true
		return 0, nil
	})
	for _, body := range []string{
		`{"argv":["true"],"wait_seconds":60,"limit_seconds":3601}`,
		`{"argv":["true"],"wait_seconds":3601,"limit_seconds":60}`,
		`{"argv":["true"],"wait_seconds":60,"limit_seconds":1e300}`,
	} {
		connection, err := net.Dial("unix", os.Getenv(SocketVariable))
		if err != nil {
			t.Fatal(err)
		}
		fmt.Fprintf(connection, "POST %s HTTP/1.0\r\nContent-Length: %d\r\n\r\n%s", Path, len(body), body)
		said, _ := io.ReadAll(connection)
		connection.Close()
		if !strings.Contains(string(said), "400 Bad Request") || !strings.Contains(string(said), "60 minutes at most") {
			t.Fatalf("%s: %s", body, said)
		}
	}
	if ran {
		t.Fatal("a step past the hour ran")
	}
}
