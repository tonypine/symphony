//go:build unix

package hostcommandcli

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

// symphony is the control API of one carried command that gives its input back as its output, or what
// answer says first.
type symphony struct {
	mu        sync.Mutex
	input     []byte
	last      bool
	given     int
	number    int64
	waiting   []piece
	alive     int
	exit      int
	cause     string
	hold      bool // the command has not ended, whatever its input
	answer    func(part string) (int, string)
	dropEvery int // every so many requests is taken and its answer lost
	requests  int
}

func (s *symphony) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	part := strings.TrimPrefix(r.URL.Path, "/api/v1/control/infrastructure/hosts/ssh_sessions/ssh_1/")
	body, _ := io.ReadAll(r.Body)
	s.mu.Lock()
	defer s.mu.Unlock()
	if r.Header.Get("Authorization") != "Bearer the-token" {
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = w.Write([]byte(`{"error":{"code":"unauthorized","message":"No."}}`))
		return
	}
	if s.answer != nil {
		if status, text := s.answer(part); status != 0 {
			w.WriteHeader(status)
			_, _ = w.Write([]byte(text))
			return
		}
	}
	var answer any = map[string]bool{"ok": true}
	switch part {
	case "keep_alive":
		s.alive++
	case "input":
		var asked struct {
			Offset int
			Data   []byte
			Last   bool
		}
		_ = json.Unmarshal(body, &asked)
		if known := len(s.input) - asked.Offset; known < len(asked.Data) {
			s.input = append(s.input, asked.Data[known:]...)
		}
		s.last = s.last || asked.Last
	case "output":
		after, _ := strconv.ParseInt(r.URL.Query().Get("after"), 10, 64)
		for len(s.waiting) > 0 && s.waiting[0].Number <= after {
			s.waiting = s.waiting[1:]
		}
		if len(s.waiting) == 0 && s.given < len(s.input) {
			s.number++
			s.waiting = append(s.waiting, piece{s.number, "stdout", s.input[s.given:]})
			s.given = len(s.input)
		}
		given := map[string]any{"pieces": s.waiting, "ending": nil}
		if len(s.waiting) == 0 {
			given["pieces"] = []piece{}
			if s.last && !s.hold {
				ending := map[string]any{"exit_status": s.exit, "cause": nil}
				if s.cause != "" {
					ending["cause"] = s.cause
				}
				given["ending"] = ending
			}
		}
		answer = given
	}
	if s.requests++; s.dropEvery > 0 && s.requests%s.dropEvery == 0 {
		w.WriteHeader(http.StatusBadGateway)
		return
	}
	_ = json.NewEncoder(w).Encode(answer)
}

func sessionOf(t *testing.T, s *symphony) Session {
	t.Setenv("SYMPHONY_CONTROL_TOKEN", "")
	server := httptest.NewServer(s)
	t.Cleanup(server.Close)
	token := filepath.Join(t.TempDir(), "control_token")
	if err := os.WriteFile(token, []byte("the-token\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	return Session{ControlURL: server.URL, TokenFile: token, SessionID: "ssh_1", GiveUpAfter: 400 * time.Millisecond}
}

// receives waits until Symphony has all of want as input.
func (s *symphony) receives(t *testing.T, want string) {
	t.Helper()
	for range 300 {
		s.mu.Lock()
		got := string(s.input)
		s.mu.Unlock()
		if got == want {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	t.Fatalf("input %q, want %q", s.input, want)
}

func TestAnyBytesGoThroughAndTheStatusIsTheCommands(t *testing.T) {
	s := &symphony{exit: 7, dropEvery: 13}
	session := sessionOf(t, s)
	// So many bytes at once on a busy machine take longer than the other tests' time without an answer.
	session.GiveUpAfter = 15 * time.Second
	input := bytes.Repeat([]byte("\x00\xff\r\n0123456789"), 21<<20/14)
	var stdout, stderr bytes.Buffer
	status, why := Carry(context.Background(), session, bytes.NewReader(input), &stdout, &stderr)
	if status != 7 || why != "" || sha256.Sum256(stdout.Bytes()) != sha256.Sum256(input) || stderr.Len() != 0 {
		t.Fatalf("status %d, %q, %d bytes of %d", status, why, stdout.Len(), len(input))
	}
}

func TestInputFromAPipeThatStaysOpenGoesAsItComes(t *testing.T) {
	s := &symphony{}
	read, write, _ := os.Pipe()
	done := make(chan int)
	session := sessionOf(t, s)
	var stdout bytes.Buffer
	go func() { status, _ := Carry(context.Background(), session, read, &stdout, io.Discard); done <- status }()
	_, _ = write.WriteString("a line\n")
	s.receives(t, "a line\n")
	_, _ = write.WriteString("no newline")
	s.receives(t, "a line\nno newline")
	_ = write.Close()
	if status := <-done; status != 0 || stdout.String() != "a line\nno newline" {
		t.Fatalf("status %d, output %q", status, stdout.String())
	}
}

// The end of the command ends this one, whatever its input still waits for.
func TestAnOpenInputDoesNotHoldAnEndedCommand(t *testing.T) {
	read, write, _ := os.Pipe()
	defer write.Close()
	s := &symphony{last: true, exit: 3}
	if status, _ := Carry(context.Background(), sessionOf(t, s), read, io.Discard, io.Discard); status != 3 {
		t.Fatalf("status %d", status)
	}
}

// On a terminal a typed line goes when it is typed and Ctrl-D ends the input. python3 gives the test
// its pseudo-terminal, and this test's own program runs on it.
func TestALineTypedOnATerminalGoesAtOnce(t *testing.T) {
	s := &symphony{exit: 5}
	session := sessionOf(t, s)
	config, _ := json.Marshal(session)
	path := filepath.Join(t.TempDir(), "session.json")
	_ = os.WriteFile(path, config, 0o600)
	release := filepath.Join(t.TempDir(), "release")
	typist := exec.Command("python3", "-I", "-c", `
import os, pty, sys, time
child, terminal = pty.fork()
if child == 0:
    os.execv(sys.argv[1], [sys.argv[1], "-test.run=TestCarryOnThisTerminal"])
os.write(terminal, b"typed\n")
while not os.path.exists(sys.argv[2]): time.sleep(0.01)
os.write(terminal, b"\x04")
try:
    while os.read(terminal, 4096): pass
except OSError: pass
sys.exit(os.waitstatus_to_exitcode(os.waitpid(child, 0)[1]))`, os.Args[0], release)
	typist.Env = append(os.Environ(), "CARRY_SESSION="+path)
	var printed bytes.Buffer
	typist.Stderr = &printed
	if err := typist.Start(); err != nil {
		t.Skipf("no python3: %v", err)
	}
	s.receives(t, "typed\n")
	_ = os.WriteFile(release, nil, 0o600)
	if err := typist.Wait(); typist.ProcessState.ExitCode() != 5 {
		t.Fatalf("status %v: %s", err, printed.String())
	}
}

func TestCarryOnThisTerminal(t *testing.T) {
	path := os.Getenv("CARRY_SESSION")
	if path == "" {
		t.Skip("run by TestALineTypedOnATerminalGoesAtOnce")
	}
	session, err := ReadSession(path)
	if err != nil {
		t.Fatal(err)
	}
	status, _ := Carry(context.Background(), session, os.Stdin, os.Stdout, os.Stderr)
	os.Exit(status)
}

// A reader that takes its time (a pager) leaves this end saying it is there, and loses nothing.
func TestOutputReadSlowlyKeepsTheSession(t *testing.T) {
	s := &symphony{}
	session := sessionOf(t, s)
	read, write := io.Pipe()
	done := make(chan int)
	go func() {
		status, _ := Carry(context.Background(), session, strings.NewReader("output"), write, io.Discard)
		done <- status
	}()
	time.Sleep(3 * session.GiveUpAfter)
	s.mu.Lock()
	alive := s.alive
	s.mu.Unlock()
	if alive < 5 {
		t.Fatalf("said it was there %d times", alive)
	}
	got := make([]byte, 6)
	if _, err := io.ReadFull(read, got); err != nil || string(got) != "output" || <-done != 0 {
		t.Fatalf("read %q: %v", got, err)
	}
}

func TestAnEndThatIsNotTheCommandsSaysWhy(t *testing.T) {
	carry := func(t *testing.T, s *symphony, change func(*Session)) (int, string) {
		session := sessionOf(t, s)
		if change != nil {
			change(&session)
		}
		return Carry(context.Background(), session, strings.NewReader("x"), io.Discard, io.Discard)
	}
	at := func(wanted string, status int, text string) func(string) (int, string) {
		return func(part string) (int, string) {
			if part == wanted {
				return status, text
			}
			return 0, ""
		}
	}
	for name, one := range map[string]struct {
		symphony *symphony
		change   func(*Session)
		status   int
		why      string
	}{
		"its cause":                  {&symphony{exit: 124, cause: "Stopped at its limit."}, nil, 124, "Stopped at its limit."},
		"Symphony restarted":         {&symphony{answer: at("output", 404, `{"error":{"code":"not_found","message":"None."}}`)}, nil, 255, "Symphony restarted while the command ran"},
		"Symphony went away":         {&symphony{answer: func(string) (int, string) { return 502, "" }}, nil, 255, "Symphony stopped answering while the command ran: it answered 502."},
		"nothing at the address":     {&symphony{}, func(s *Session) { s.ControlURL = "http://127.0.0.1:1" }, 255, "Symphony stopped answering while the command ran: dial tcp"},
		"the token refused":          {&symphony{}, func(s *Session) { t.Setenv("SYMPHONY_CONTROL_TOKEN", "other") }, 255, "No."},
		"no token":                   {&symphony{}, func(s *Session) { s.TokenFile = "/nowhere" }, 255, "Symphony's control token could not be read"},
		"input refused":              {&symphony{hold: true, answer: at("input", 422, `{"error":{"code":"gap","message":"The request leaves out bytes."}}`)}, nil, 255, "The command's input could not be sent: The request leaves out bytes."},
		"input after the end is not": {&symphony{last: true, exit: 4, answer: at("input", 409, `{"error":{"code":"ended","message":"Ended."}}`)}, nil, 4, ""},
	} {
		t.Run(name, func(t *testing.T) {
			status, why := carry(t, one.symphony, one.change)
			if status != one.status || !strings.Contains(why, one.why) || (one.why == "") != (why == "") {
				t.Fatalf("status %d, %q", status, why)
			}
		})
	}
}

func TestABusySymphonyIsAskedAgain(t *testing.T) {
	asked := map[string]int{}
	s := &symphony{}
	s.answer = func(part string) (int, string) {
		if asked[part]++; asked[part] < 12 && part != "keep_alive" {
			return 503, `{"error":{"code":"busy","message":"Busy."}}`
		}
		return 0, ""
	}
	var stdout bytes.Buffer
	if status, why := Carry(context.Background(), sessionOf(t, s), strings.NewReader("x"), &stdout, io.Discard); status != 0 || stdout.String() != "x" {
		t.Fatalf("status %d, %q, output %q", status, why, stdout.String())
	}
}

func TestAReaderThatWentAwayEndsIt(t *testing.T) {
	read, write := io.Pipe()
	_ = read.Close()
	if status, why := Carry(context.Background(), sessionOf(t, &symphony{hold: true}), strings.NewReader("x"), write, io.Discard); status != StatusClosed || why != "" {
		t.Fatalf("status %d, %q", status, why)
	}
}
