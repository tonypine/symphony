//go:build !windows

package desktop

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// newSessions is a host whose console user is console, with its own desktop lock.
func newSessions(t *testing.T, console string) *Sessions {
	t.Helper()
	return &Sessions{
		Lock:    &Lock{Path: filepath.Join(t.TempDir(), "symphony-desktop.lock"), Holder: "test"},
		User:    "symphony-desktop",
		Console: func(context.Context) (string, error) { return console, nil },
	}
}

// echoing is an adapter that answers each line with "echo: <line>" until its input ends.
func echoing(pass string) Session {
	return Session{Adapter: []string{"/bin/sh", "-c", `while read -r line; do echo "echo: $line"; done`}, Pass: pass}
}

func say(t *testing.T, session io.ReadWriter, reader *bufio.Reader, line string) {
	t.Helper()
	if _, err := io.WriteString(session, line+"\n"); err != nil {
		t.Fatal(err)
	}
	answer, err := reader.ReadString('\n')
	if err != nil || answer != "echo: "+line+"\n" {
		t.Fatalf("answer %q, %v", answer, err)
	}
}

// startsWithin answers whether a session of pass starts within limit.
func startsWithin(t *testing.T, sessions *Sessions, pass string, limit time.Duration) (io.ReadWriteCloser, bool) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), limit)
	defer cancel()
	session, err := sessions.Start(ctx, echoing(pass))
	if errors.Is(err, context.DeadlineExceeded) {
		return nil, false
	}
	if err != nil {
		t.Fatal(err)
	}
	return session, true
}

func TestASessionRelaysTheAdaptersStdio(t *testing.T) {
	sessions := newSessions(t, "symphony-desktop")
	session, err := sessions.Start(context.Background(), echoing("pass-1"))
	if err != nil {
		t.Fatal(err)
	}
	defer session.Close()
	reader := bufio.NewReader(session)
	say(t, session, reader, `{"method":"hello"}`)
	say(t, session, reader, "second")
}

func TestASecondPassWaitsOnTheLockWhileTheFirstHoldsIt(t *testing.T) {
	sessions := newSessions(t, "symphony-desktop")
	first, err := sessions.Start(context.Background(), echoing("pass-1"))
	if err != nil {
		t.Fatal(err)
	}
	if _, started := startsWithin(t, sessions, "pass-2", 500*time.Millisecond); started {
		t.Fatal("a second pass's session started while the first held the desktop")
	}
	if err := first.Close(); err != nil {
		t.Fatal(err)
	}
	second, started := startsWithin(t, sessions, "pass-2", 3*time.Second)
	if !started {
		t.Fatal("the second pass's session did not start once the first closed")
	}
	second.Close()
}

func TestThePassesSessionsShareTheLock(t *testing.T) {
	sessions := newSessions(t, "symphony-desktop")
	primary, err := sessions.Start(context.Background(), echoing("pass-1"))
	if err != nil {
		t.Fatal(err)
	}
	catalog, started := startsWithin(t, sessions, "pass-1", 500*time.Millisecond)
	if !started {
		t.Fatal("the pass's second session waited on its first")
	}
	// The lock is the pass's while either session lives.
	primary.Close()
	if _, started := startsWithin(t, sessions, "pass-2", 500*time.Millisecond); started {
		t.Fatal("another pass took the desktop while the pass still had a session")
	}
	catalog.Close()
	other, started := startsWithin(t, sessions, "pass-2", 3*time.Second)
	if !started {
		t.Fatal("the lock was not given back when the pass's last session closed")
	}
	other.Close()
}

func TestTheLockIsFreeAfterTheAdapterExitsNonZero(t *testing.T) {
	sessions := newSessions(t, "symphony-desktop")
	crashing := Session{Adapter: []string{"/bin/sh", "-c", "read -r line; exit 3"}, Pass: "pass-1"}
	session, err := sessions.Start(context.Background(), crashing)
	if err != nil {
		t.Fatal(err)
	}
	io.WriteString(session, "boom\n")
	if _, err := io.ReadAll(session); err != nil {
		t.Fatal(err)
	}
	// Its connection is still open: the adapter's end alone gives the desktop back.
	other, started := startsWithin(t, sessions, "pass-2", 3*time.Second)
	if !started {
		t.Fatal("the lock stayed taken after the adapter crashed")
	}
	other.Close()
	session.Close()
}

func TestAnAdapterThatDiesAtItsStartGivesItsStderrAndExitStatus(t *testing.T) {
	sessions := newSessions(t, "symphony-desktop")
	var stderr strings.Builder
	dying := Session{Adapter: []string{"/bin/sh", "-c", "echo 'Error: EACCES: permission denied' >&2; exit 1"}, Pass: "pass-1", Stderr: &stderr}
	session, err := sessions.Start(context.Background(), dying)
	if err != nil {
		t.Fatal(err)
	}
	defer session.Close()
	if _, err := io.ReadAll(session); err != nil {
		t.Fatal(err)
	}
	var exit *exec.ExitError
	if err := session.(interface{ Wait() error }).Wait(); !errors.As(err, &exit) || exit.ExitCode() != 1 {
		t.Fatalf("wait: %v", err)
	}
	if stderr.String() != "Error: EACCES: permission denied\n" {
		t.Fatalf("stderr %q", stderr.String())
	}
}

func TestAProcessTheAdapterLeftHoldingItsStderrDoesNotHoldItsEnd(t *testing.T) {
	previous := stderrDrainGrace
	stderrDrainGrace = 100 * time.Millisecond
	t.Cleanup(func() { stderrDrainGrace = previous })
	sessions := newSessions(t, "symphony-desktop")
	var stderr strings.Builder
	// The sleeper leaves the adapter's group, so the group's kill does not end it.
	leaving := Session{Adapter: []string{"/usr/bin/perl", "-e", "print STDERR qq(before\n); if (fork() == 0) { POSIX::setsid(); sleep 3; exit } exit 2", "-MPOSIX"}, Pass: "pass-1", Stderr: &stderr}
	session, err := sessions.Start(context.Background(), leaving)
	if err != nil {
		t.Fatal(err)
	}
	defer session.Close()
	ended := make(chan error, 1)
	go func() { ended <- session.(interface{ Wait() error }).Wait() }()
	select {
	case err := <-ended:
		var exit *exec.ExitError
		if !errors.As(err, &exit) || exit.ExitCode() != 2 {
			t.Fatalf("wait: %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the adapter's end waited on its stderr")
	}
	if stderr.String() != "before\n" {
		t.Fatalf("stderr %q", stderr.String())
	}
}

func TestTheLockIsFreeAfterTheConnectionDropsAndAnAdapterThatIgnoresItsInputIsKilled(t *testing.T) {
	previous := sessionStopGrace
	t.Cleanup(func() { sessionStopGrace = previous })
	sessionStopGrace = 100 * time.Millisecond
	sessions := newSessions(t, "symphony-desktop")
	stubborn := Session{Adapter: []string{"/bin/sh", "-c", `trap "" TERM; sleep 30 & wait`}, Pass: "pass-1"}
	session, err := sessions.Start(context.Background(), stubborn)
	if err != nil {
		t.Fatal(err)
	}
	began := time.Now()
	if err := session.Close(); err != nil {
		t.Fatal(err)
	}
	if took := time.Since(began); took > 3*time.Second {
		t.Fatalf("closing took %s", took)
	}
	other, started := startsWithin(t, sessions, "pass-2", 3*time.Second)
	if !started {
		t.Fatal("the lock stayed taken after the connection dropped")
	}
	other.Close()
	// A second close is harmless.
	if err := session.Close(); err != nil {
		t.Fatal(err)
	}
}

func TestASessionIsRefusedWhileTheConsoleUserIsNotTheDesktopUser(t *testing.T) {
	for _, console := range []string{"tony", ""} {
		sessions := newSessions(t, console)
		_, err := sessions.Start(context.Background(), echoing("pass-1"))
		if err == nil || !strings.Contains(err.Error(), "symphony-desktop") {
			t.Fatalf("console %q: %v", console, err)
		}
		// Refused before the lock: another pass is not held up by it.
		release, err := sessions.Lock.Take(context.Background(), manifest.DesktopTurn{})
		if err != nil {
			t.Fatal(err)
		}
		release()
	}
}

func TestASessionWithoutACommandIsRefused(t *testing.T) {
	sessions := newSessions(t, "symphony-desktop")
	if _, err := sessions.Start(context.Background(), Session{Pass: "pass-1"}); err == nil {
		t.Fatal("a session without a command started")
	}
}

func TestAPassWaitingOnTheLockEndsWithItsContext(t *testing.T) {
	sessions := newSessions(t, "symphony-desktop")
	first, err := sessions.Start(context.Background(), echoing("pass-1"))
	if err != nil {
		t.Fatal(err)
	}
	defer first.Close()
	// Two sessions of pass-2 wait together; both give up with their context.
	results := make(chan error, 2)
	for range 2 {
		go func() {
			ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
			defer cancel()
			_, err := sessions.Start(ctx, echoing("pass-2"))
			results <- err
		}()
	}
	for range 2 {
		if err := <-results; !errors.Is(err, context.DeadlineExceeded) {
			t.Fatalf("waiting ended with %v", err)
		}
	}
}

func TestAnAdapterThatCannotStartGivesTheLockBack(t *testing.T) {
	sessions := newSessions(t, "symphony-desktop")
	if _, err := sessions.Start(context.Background(), Session{Adapter: []string{"/nowhere/adapter"}, Pass: "pass-1"}); err == nil {
		t.Fatal("a missing adapter started")
	}
	other, started := startsWithin(t, sessions, "pass-2", 3*time.Second)
	if !started {
		t.Fatal("the lock stayed taken after the adapter failed to start")
	}
	other.Close()
}

func TestThePassOpensWhatItsSessionsReadOnceAndClosesItWhenItsLastSessionEnds(t *testing.T) {
	sessions := newSessions(t, "symphony-desktop")
	opens, closes := make(chan struct{}, 4), make(chan struct{}, 4)
	opening := func(pass string) Session {
		session := echoing(pass)
		session.Open = func() (func(), error) {
			opens <- struct{}{}
			return func() { closes <- struct{}{} }, nil
		}
		return session
	}
	primary, err := sessions.Start(context.Background(), opening("pass-1"))
	if err != nil {
		t.Fatal(err)
	}
	catalog, err := sessions.Start(context.Background(), opening("pass-1"))
	if err != nil {
		t.Fatal(err)
	}
	if len(opens) != 1 {
		t.Fatalf("the pass opened %d times for two sessions", len(opens))
	}
	primary.Close()
	select {
	case <-closes:
		t.Fatal("closed while the pass still had a session")
	case <-time.After(300 * time.Millisecond):
	}
	catalog.Close()
	select {
	case <-closes:
	case <-time.After(3 * time.Second):
		t.Fatal("not closed when the pass's last session ended")
	}
}

// A pass takes its home once, before the desktop lock, says its note in its record, and at its end ends what it left before it closes what it opened,
// and gives the home back once the lock is given back.
func TestAPassTakesItsHomeBeforeTheLockAndHandsItBackAfter(t *testing.T) {
	sessions := newSessions(t, "symphony-desktop")
	var mu sync.Mutex
	var order []string
	note := func(what string) {
		holder, _ := os.ReadFile(sessions.Lock.Path)
		mu.Lock()
		defer mu.Unlock()
		order = append(order, what+" held="+strconv.FormatBool(strings.Contains(string(holder), "runner=test")))
	}
	sessions.Processes = func(context.Context) ([]Process, error) {
		note("leftovers")
		return nil, nil
	}
	var record, second bytes.Buffer
	homing := func(stderr *bytes.Buffer) Session {
		session := echoing("pass-1")
		session.Stderr = stderr
		session.Home = func(context.Context) (func(), string, error) {
			note("home")
			return func() { note("after") }, "the home is handed back in parts", nil
		}
		session.Open = func() (func(), error) {
			note("open")
			return func() { note("close") }, nil
		}
		return session
	}
	primary, err := sessions.Start(context.Background(), homing(&record))
	if err != nil {
		t.Fatal(err)
	}
	catalog, err := sessions.Start(context.Background(), homing(&second))
	if err != nil {
		t.Fatal(err)
	}
	primary.Close()
	catalog.Close()
	if _, err := sessions.AwaitEnd(context.Background(), "pass-1"); err != nil {
		t.Fatal(err)
	}
	sessions.Drain()
	mu.Lock()
	defer mu.Unlock()
	got := strings.Join(slices.Compact(order), ", ")
	if got != "home held=false, leftovers held=true, open held=true, leftovers held=true, close held=true, leftovers held=true, after held=false" {
		t.Fatalf("order: %s", got)
	}
	// The home's note is the pass's record (its first session's stderr), once.
	if record.String() != "the home is handed back in parts\n" || second.Len() != 0 {
		t.Fatalf("records %q, %q", record.String(), second.String())
	}
}

func TestAPassThatCannotOpenWhatItsSessionsReadStartsNoneAndGivesTheLockBack(t *testing.T) {
	sessions := newSessions(t, "symphony-desktop")
	refused := echoing("pass-1")
	refused.Open = func() (func(), error) { return nil, errors.New("the desktop user left") }
	if _, err := sessions.Start(context.Background(), refused); err == nil || !strings.Contains(err.Error(), "the desktop user left") {
		t.Fatalf("the session started: %v", err)
	}
	other, started := startsWithin(t, sessions, "pass-2", 3*time.Second)
	if !started {
		t.Fatal("the lock stayed taken after the pass could not open")
	}
	other.Close()
}
