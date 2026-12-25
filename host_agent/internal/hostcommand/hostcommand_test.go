//go:build unix

package hostcommand

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/commands"
)

// symphony is the agent channel's host commands as Symphony answers them, one session each.
type symphony struct {
	*httptest.Server
	mu       sync.Mutex
	sessions map[string]*session
	// drops answers this many requests of a path's last part as a proxy does with Symphony away,
	// after Symphony took them (the answer is lost).
	drops map[string]int
}

type session struct {
	claim          string
	input          []byte
	inputOpen      bool
	stdout, stderr bytes.Buffer
	next           int64
	full           bool
	stop           bool
	end            *channelEnd
	ended          chan struct{}
}

type channelEnd struct {
	ExitStatus int    `json:"exit_status"`
	Cause      string `json:"cause"`
}

// TestMain lets this program be the agent's own: the end of a command's bound, and an agent that dies.
func TestMain(m *testing.M) {
	if len(os.Args) > 1 && os.Args[1] == BoundSubcommand {
		os.Exit(Bound(os.Args[2:]))
	}
	if len(os.Args) > 2 && os.Args[1] == "a-filler" {
		os.Exit(aFiller(os.Args[2]))
	}
	if len(os.Args) > 2 && os.Args[1] == "a-detacher" {
		os.Exit(aDetacher(os.Args[2]))
	}
	if len(os.Args) > 2 && os.Args[1] == "a-writer" {
		aWriter(os.Args[2])
	}
	if len(os.Args) > 5 && os.Args[1] == "an-agent" {
		anAgent(os.Args[2], os.Args[3], os.Args[4], os.Args[5])
		os.Exit(0)
	}
	os.Exit(m.Run())
}

// helper is the shell text that runs this test program as one of its helpers (TestMain), so a test's
// command needs no interpreter the machine may lack. A race-detector build sleeps a second as it
// exits unless told not to, which would keep the helper past a command's limit.
func helper(name, file string) string {
	quote := func(s string) string { return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'" }
	return "GORACE=atexit_sleep_ms=0 " + quote(os.Args[0]) + " " + name + " " + quote(file)
}

// aFiller writes to its stdout without blocking until 0.3 s pass with nothing more fitting, writes
// how many bytes it wrote to file, and ends with status 4.
func aFiller(file string) int {
	if err := syscall.SetNonblock(1, true); err != nil {
		return 1
	}
	chunk := bytes.Repeat([]byte("x"), 4096)
	wrote, since := 0, time.Now()
	for time.Since(since) < 300*time.Millisecond {
		n, err := syscall.Write(1, chunk)
		if n > 0 {
			wrote += n
			since = time.Now()
		}
		if err != nil {
			time.Sleep(10 * time.Millisecond)
		}
	}
	if os.WriteFile(file, []byte(strconv.Itoa(wrote)), 0o600) != nil {
		return 1
	}
	return 4
}

// aDetacher starts aWriter in a session of its own, sharing its stdout, and ends without waiting.
func aDetacher(file string) int {
	writer := exec.Command(os.Args[0], "a-writer", file)
	writer.Stdout = os.Stdout
	writer.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if writer.Start() != nil {
		return 1
	}
	return 0
}

// aWriter writes its pid to file, then an x to its stdout every 20 ms until it is killed.
func aWriter(file string) {
	_ = os.WriteFile(file, []byte(strconv.Itoa(os.Getpid())), 0o600)
	for {
		_, _ = os.Stdout.Write([]byte("x"))
		time.Sleep(20 * time.Millisecond)
	}
}

func newSymphony(t *testing.T) *symphony {
	s := &symphony{sessions: map[string]*session{}, drops: map[string]int{}}
	s.Server = httptest.NewServer(s)
	t.Cleanup(s.Close)
	return s
}

func (s *symphony) open(id string, input []byte) *session {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.sessions[id] = &session{input: input, next: 1, ended: make(chan struct{})}
	return s.sessions[id]
}

func (s *symphony) change(change func()) {
	s.mu.Lock()
	defer s.mu.Unlock()
	change()
}

func (s *symphony) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/agent/host_commands/"), "/")
	body, _ := io.ReadAll(r.Body)
	if parts[1] == "stop" {
		// Symphony holds this one while there is nothing to say: answered at once, the agent asks all the time.
		time.Sleep(20 * time.Millisecond)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	status, answer := s.answer(parts[0], parts[1], r, body)
	if s.drops[parts[1]] > 0 {
		s.drops[parts[1]]--
		w.WriteHeader(http.StatusBadGateway)
		return
	}
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(answer)
}

func (s *symphony) answer(id, part string, r *http.Request, body []byte) (int, any) {
	refuse := func(status int, code string) (int, any) {
		return status, map[string]any{"error": map[string]string{"code": code, "message": code}}
	}
	held := s.sessions[id]
	if held == nil {
		return refuse(http.StatusNotFound, "not_found")
	}
	ok := map[string]bool{"ok": true}
	switch part {
	case "claim":
		var asked struct{ Claim string }
		_ = json.Unmarshal(body, &asked)
		if held.claim != "" && held.claim != asked.Claim {
			return refuse(http.StatusConflict, "already_claimed")
		}
		held.claim = asked.Claim
	case "input":
		offset, _ := strconv.Atoi(r.URL.Query().Get("offset"))
		upTo := min(len(held.input), offset+100_000)
		return http.StatusOK, channel.HostCommandInput{Data: held.input[offset:upTo], End: upTo == len(held.input) && !held.inputOpen}
	case "stop":
		return http.StatusOK, map[string]bool{"stop": held.stop}
	case "output":
		var piece channel.HostCommandOutput
		_ = json.Unmarshal(body, &piece)
		if held.full {
			return refuse(http.StatusServiceUnavailable, "full")
		}
		if piece.Number == held.next {
			held.next++
			map[string]*bytes.Buffer{"stdout": &held.stdout, "stderr": &held.stderr}[piece.Stream].Write(piece.Data)
		}
	case "end":
		if held.end == nil {
			held.end = &channelEnd{}
			_ = json.Unmarshal(body, held.end)
			close(held.ended)
		}
	}
	return http.StatusOK, ok
}

func newRunner(s *symphony) *Runner {
	return &Runner{
		Symphony: channel.New(s.URL+"/agent", "agc_1.secret"), Log: log.New(io.Discard, "", 0),
		LostAfter: 600 * time.Millisecond, KillAfter: 300 * time.Millisecond, DrainFor: 300 * time.Millisecond, BoundAfter: 500 * time.Millisecond, RetryEvery: 10 * time.Millisecond,
	}
}

func command(id, text string, limitSeconds int) commands.Command {
	data, _ := json.Marshal(map[string]any{"type": Type, "session_id": id, "command": text, "time_limit_seconds": limitSeconds})
	return commands.Command{ID: 1, Type: Type, Data: data}
}

func start(t *testing.T, r *Runner, id, text string, limitSeconds int) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	if err := r.Start(ctx, command(id, text, limitSeconds)); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { cancel(); r.Wait() })
}

func ending(t *testing.T, held *session) channelEnd {
	t.Helper()
	select {
	case <-held.ended:
		return *held.end
	case <-time.After(20 * time.Second):
		t.Fatal("the command's end never came")
		return channelEnd{}
	}
}

func TestACommandsStreamsAndStatusAreItsOwn(t *testing.T) {
	s := newSymphony(t)
	held := s.open("ssh_1", []byte("the input"))
	start(t, newRunner(s), "ssh_1", "cat; echo ' and an error' >&2; exit 7", 60)
	if got := ending(t, held); got != (channelEnd{ExitStatus: 7}) {
		t.Fatalf("end = %+v", got)
	}
	if held.stdout.String() != "the input" || held.stderr.String() != " and an error\n" {
		t.Fatalf("stdout %q, stderr %q", held.stdout.String(), held.stderr.String())
	}
}

func TestLargeInputAndOutputComeWholeThroughLostAnswers(t *testing.T) {
	s := newSymphony(t)
	input := bytes.Repeat([]byte("0123456789abcdef\x00\xff\n"), 5<<20/19)
	held := s.open("ssh_1", input)
	s.drops = map[string]int{"claim": 2, "input": 3, "output": 3, "end": 2, "stop": 1}
	start(t, newRunner(s), "ssh_1", "tee /dev/stderr", 60)
	if got := ending(t, held); got.ExitStatus != 0 {
		t.Fatalf("end = %+v", got)
	}
	want := sha256.Sum256(input)
	if sha256.Sum256(held.stdout.Bytes()) != want || sha256.Sum256(held.stderr.Bytes()) != want {
		t.Fatalf("stdout %d bytes, stderr %d, want %d the same", held.stdout.Len(), held.stderr.Len(), len(input))
	}
}

func TestACommandIsRunByItsFirstClaimOnly(t *testing.T) {
	s := newSymphony(t)
	marker := filepath.Join(t.TempDir(), "ran")
	s.open("ssh_1", nil).claim = "an agent before this one"
	r := newRunner(s)
	start(t, r, "ssh_1", "echo x >> "+marker, 60)
	start(t, r, "ssh_unknown", "echo x >> "+marker, 60)
	r.Wait()
	if _, err := os.Stat(marker); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("a command claimed before, or unknown to Symphony, ran")
	}
}

// group writes its own pid and its child's, then both wait, deaf to SIGTERM. The pids come last: a test
// may kill the agent once it has them, and the shell writing to the dead agent's pipe would end by
// itself, its child then left running as any other that a command leaves.
func group(t *testing.T) (string, func() []int) {
	file := filepath.Join(t.TempDir(), "pids")
	text := fmt.Sprintf(`trap '' TERM; sleep 300 & echo started; echo "$$ $!" > %s.new; mv %s.new %s; wait; sleep 300`, file, file, file)
	return text, func() []int {
		for range 500 {
			if data, err := os.ReadFile(file); err == nil {
				var shell, child int
				_, _ = fmt.Sscan(string(data), &shell, &child)
				return []int{shell, child}
			}
			time.Sleep(10 * time.Millisecond)
		}
		t.Fatal("the command never started")
		return nil
	}
}

func gone(t *testing.T, pids []int) {
	t.Helper()
	for _, pid := range pids {
		for tries := 0; syscall.Kill(pid, 0) == nil; tries++ {
			if tries > 300 {
				t.Fatalf("process %d still runs", pid)
			}
			time.Sleep(10 * time.Millisecond)
		}
	}
}

func TestTheWholeGroupEndsWhenAskedAtTheLimitAndWhenSymphonyIsLost(t *testing.T) {
	t.Run("asked to stop", func(t *testing.T) {
		s := newSymphony(t)
		held := s.open("ssh_1", nil)
		text, pids := group(t)
		start(t, newRunner(s), "ssh_1", text, 60)
		running := pids()
		s.change(func() { held.stop = true })
		if got := ending(t, held); got.ExitStatus != StatusInterrupted {
			t.Fatalf("end = %+v", got)
		}
		gone(t, running)
	})
	t.Run("at its limit, with what it printed", func(t *testing.T) {
		s := newSymphony(t)
		held := s.open("ssh_1", nil)
		text, pids := group(t)
		start(t, newRunner(s), "ssh_1", text, 1)
		if got := ending(t, held); got.ExitStatus != StatusTimeLimit || got.Cause != "The command was stopped at its time limit of 1s." {
			t.Fatalf("end = %+v", got)
		}
		if held.stdout.String() != "started\n" {
			t.Fatalf("stdout %q", held.stdout.String())
		}
		gone(t, pids())
	})
	t.Run("Symphony forgot it", func(t *testing.T) {
		s := newSymphony(t)
		s.open("ssh_1", nil).inputOpen = true
		text, pids := group(t)
		start(t, newRunner(s), "ssh_1", text, 60)
		running := pids()
		s.change(func() { delete(s.sessions, "ssh_1") })
		gone(t, running)
	})
	t.Run("Symphony does not answer", func(t *testing.T) {
		s := newSymphony(t)
		s.open("ssh_1", nil)
		text, pids := group(t)
		start(t, newRunner(s), "ssh_1", text, 60)
		running := pids()
		s.change(func() { s.drops = map[string]int{"stop": 1 << 30, "end": 1 << 30} })
		gone(t, running)
	})
	t.Run("the agent stops", func(t *testing.T) {
		s := newSymphony(t)
		held := s.open("ssh_1", nil)
		text, pids := group(t)
		ctx, cancel := context.WithCancel(context.Background())
		r := newRunner(s)
		if err := r.Start(ctx, command("ssh_1", text, 60)); err != nil {
			t.Fatal(err)
		}
		running := pids()
		cancel()
		r.Wait()
		if got := ending(t, held); got.ExitStatus != StatusLost || !strings.Contains(got.Cause, "agent stopped") {
			t.Fatalf("end = %+v", got)
		}
		gone(t, running)
	})
}

// The agent's stop fails the requests under way: whichever of them is seen first, the command's end
// says the agent stopped, not that Symphony was lost.
func TestARequestTheAgentsStopEndedIsNoLostSymphony(t *testing.T) {
	for name, carried := range map[string]func(context.Context, *Runner, *link, func(end)){
		"input": func(ctx context.Context, r *Runner, l *link, stop func(end)) {
			read, write, err := os.Pipe()
			if err != nil {
				t.Fatal(err)
			}
			defer read.Close()
			r.carryInput(ctx, l, write, stop)
		},
		"stop": func(ctx context.Context, r *Runner, l *link, stop func(end)) { r.watchForStop(ctx, l, stop) },
		"output": func(ctx context.Context, r *Runner, l *link, stop func(end)) {
			output := newOutbox()
			output.put("stdout", []byte("some"))
			r.sendOutput(ctx, l, output, stop)
		},
	} {
		t.Run(name, func(t *testing.T) {
			s := newSymphony(t)
			s.open("ssh_1", nil)
			r := newRunner(s)
			ctx, cancel := context.WithCancel(context.Background())
			cancel()
			carried(ctx, r, &link{session: "ssh_1", heard: time.Now(), lostAfter: time.Minute, retryEvery: time.Millisecond}, func(why end) {
				t.Errorf("the command was ended with %+v", why)
			})
		})
	}
}

// With no room at Symphony the command's own writes wait: it does not run on, and the agent does not
// hold its output.
func TestACommandWaitsForRoomForItsOutput(t *testing.T) {
	s := newSymphony(t)
	held := s.open("ssh_1", nil)
	held.full = true
	marker := filepath.Join(t.TempDir(), "wrote")
	start(t, newRunner(s), "ssh_1", "head -c 5000000 /dev/zero; touch "+marker, 60)
	// Longer than LostAfter and DrainFor: a Symphony with no room is not a lost one.
	time.Sleep(1200 * time.Millisecond)
	if _, err := os.Stat(marker); err == nil {
		t.Fatal("the command wrote 5 MB with no room for them")
	}
	s.change(func() { held.full = false })
	if got := ending(t, held); got.ExitStatus != 0 || held.stdout.Len() != 5000000 {
		t.Fatalf("end = %+v with %d bytes", got, held.stdout.Len())
	}
}

func TestOutputWaitingWhenACommandEndsIsKept(t *testing.T) {
	s := newSymphony(t)
	held := s.open("ssh_1", nil)
	held.full = true
	start(t, newRunner(s), "ssh_1", "head -c 1100000 /dev/zero; echo the end", 60)
	time.Sleep(time.Second)
	s.change(func() { held.full = false })
	ending(t, held)
	if held.stdout.Len() != 1100000+len("the end\n") {
		t.Fatalf("%d bytes", held.stdout.Len())
	}
}

func TestWhatACommandLeavesInTheBackgroundStaysAndHoldsNothing(t *testing.T) {
	s := newSymphony(t)
	held := s.open("ssh_1", nil)
	file := filepath.Join(t.TempDir(), "pid")
	start(t, newRunner(s), "ssh_1", "sleep 30 & echo $! > "+file+"; echo done", 60)
	if got := ending(t, held); got.ExitStatus != 0 || held.stdout.String() != "done\n" {
		t.Fatalf("end = %+v, stdout %q", got, held.stdout.String())
	}
	data, _ := os.ReadFile(file)
	pid, _ := strconv.Atoi(strings.TrimSpace(string(data)))
	if syscall.Kill(pid, 0) != nil {
		t.Fatal("the background process was ended")
	}
	_ = syscall.Kill(pid, syscall.SIGKILL)
}

// A process that left the group and goes on writing does not hold the session past its limit: the
// command ended by itself, so its status is its own and what it wrote is all there.
func TestADetachedWriterDoesNotOutliveTheLimit(t *testing.T) {
	s := newSymphony(t)
	held := s.open("ssh_1", nil)
	file := filepath.Join(t.TempDir(), "pid")
	start(t, newRunner(s), "ssh_1", helper("a-detacher", file)+"; echo first; exit 3", 1)
	select {
	case <-held.ended:
	case <-time.After(6 * time.Second):
		t.Error("the detached process held the session")
	}
	if data, err := os.ReadFile(file); err == nil {
		pid, _ := strconv.Atoi(string(data))
		_ = syscall.Kill(pid, syscall.SIGKILL)
	}
	if got := ending(t, held); got != (channelEnd{ExitStatus: 3}) || !strings.Contains(held.stdout.String(), "first\n") {
		t.Fatalf("end = %+v, stdout %q", got, held.stdout.String())
	}
}

// The limit is the command's, not its reader's: one that ended by itself keeps its status and all it
// wrote, however long after the limit the person reads it.
func TestACommandThatEndedBeforeItsLimitIsNotCutByASlowReader(t *testing.T) {
	s := newSymphony(t)
	held := s.open("ssh_1", nil)
	held.full = true
	file := filepath.Join(t.TempDir(), "wrote")
	// It fills the agent and the pipe, and ends once no more fits: the last of it is still in the pipe.
	start(t, newRunner(s), "ssh_1", helper("a-filler", file), 2)
	time.Sleep(3 * time.Second)
	data, err := os.ReadFile(file)
	if err != nil {
		t.Fatal("the command did not end by itself: the test shows nothing")
	}
	wrote, _ := strconv.Atoi(string(data))
	s.change(func() { held.full = false })
	if got := ending(t, held); got != (channelEnd{ExitStatus: 4}) || held.stdout.Len() != wrote {
		t.Fatalf("end = %+v with %d bytes of %d", got, held.stdout.Len(), wrote)
	}
}

// An agent killed with a command running, and never started again, as a process of its own.
func TestACommandEndsAtItsLimitWithItsAgentDead(t *testing.T) {
	t.Run("the whole group, deaf to SIGTERM", func(t *testing.T) {
		s := newSymphony(t)
		s.open("ssh_1", nil)
		text, pids := group(t)
		agent := deadlyAgent(t, s, t.TempDir(), text)
		running := pids()
		_ = agent.Process.Kill()
		_ = agent.Wait()
		for _, pid := range running {
			if syscall.Kill(pid, 0) != nil {
				t.Fatal("the command ended with its agent: the test shows nothing")
			}
		}
		gone(t, running)
	})
	t.Run("but not what a command that ended left running", func(t *testing.T) {
		s := newSymphony(t)
		s.open("ssh_1", nil)
		dir := t.TempDir()
		file, over := filepath.Join(dir, "pid"), filepath.Join(dir, "over")
		agent := deadlyAgent(t, s, dir, "sleep 30 >/dev/null 2>&1 & echo $! > "+file+"; sleep 0.5; echo > "+over)
		kept := filepath.Join(dir, "running", "ssh_1")
		waitFor(t, func() bool { data, _ := os.ReadFile(file); return len(data) > 0 })
		_ = agent.Process.Kill()
		_ = agent.Wait()
		if _, err := os.Stat(kept); err != nil {
			t.Fatal("the command ended with its agent: the test shows nothing")
		}
		waitFor(t, func() bool { _, err := os.Stat(over); return err == nil })
		// No longer kept as running, so the next agent leaves its scope alone.
		waitFor(t, func() bool { _, err := os.Stat(kept); return errors.Is(err, os.ErrNotExist) })
		time.Sleep(2 * time.Second)
		data, _ := os.ReadFile(file)
		pid, _ := strconv.Atoi(strings.TrimSpace(string(data)))
		if syscall.Kill(pid, 0) != nil {
			t.Fatal("what the command left running was ended at its limit")
		}
		_ = syscall.Kill(pid, syscall.SIGKILL)
	})
}

// The parent that keeps a command's limit killed alone (out of memory): nothing would end the command any
// more, so the agent does.
func TestACommandWhoseParentIsKilledEndsWithIt(t *testing.T) {
	s := newSymphony(t)
	held := s.open("ssh_1", nil)
	file := filepath.Join(t.TempDir(), "parent")
	text, pids := group(t)
	r := newRunner(s)
	scopes, calls := fakeScopes(t, "none")
	r.Scopes = scopes
	start(t, r, "ssh_1", "echo $PPID > "+file+"; "+text, 60)
	running := pids()
	data, _ := os.ReadFile(file)
	parent, _ := strconv.Atoi(strings.TrimSpace(string(data)))
	if err := syscall.Kill(parent, syscall.SIGKILL); err != nil {
		t.Fatal(err)
	}
	if got := ending(t, held); got.ExitStatus != 137 || !strings.Contains(got.Cause, "the process that keeps its time limit was killed") {
		t.Fatalf("end = %+v", got)
	}
	gone(t, running)
	// What left the group is in the scope still: it is ended whole.
	if !strings.Contains(calls(), "systemctl kill --signal=SIGKILL symphony-host-command-ssh_1.scope") {
		t.Fatalf("calls: %s", calls())
	}
}

func waitFor(t *testing.T, check func() bool) {
	t.Helper()
	for range 500 {
		if check() {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("it never came")
}

// deadlyAgent is this test program run as an agent (TestMain) that runs text, for a second at most, in
// fake scopes kept in dir.
func deadlyAgent(t *testing.T, s *symphony, dir, text string) *exec.Cmd {
	t.Helper()
	systemdRun := filepath.Join(dir, "systemd-run")
	if err := os.WriteFile(systemdRun, []byte("#!/bin/sh\nwhile [ \"$1\" != -- ]; do shift; done; shift; exec \"$@\"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	agent := exec.Command(os.Args[0], "an-agent", s.URL, dir, systemdRun, text)
	if err := agent.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = agent.Process.Kill() })
	return agent
}

func anAgent(url, dir, systemdRun, text string) {
	r := newRunner(&symphony{Server: &httptest.Server{URL: url}})
	r.Scopes = &Scopes{Dir: filepath.Join(dir, "running"), SystemdRun: systemdRun}
	_ = r.Start(context.Background(), command("ssh_1", text, 1))
	r.Wait()
}

func TestTwoCommandsRunAtOnceAndAnUpdateWaitsForThem(t *testing.T) {
	s := newSymphony(t)
	one, two := s.open("ssh_1", []byte("x")), s.open("ssh_2", nil)
	one.inputOpen = true
	r := newRunner(s)
	start(t, r, "ssh_1", "cat", 60)
	var declined *commands.Declined
	if err := r.HoldForUpdate(); !errors.As(err, &declined) {
		t.Fatalf("an update with a command running: %v", err)
	}
	start(t, r, "ssh_2", "kill -9 $$", 60)
	if got := ending(t, two); got.ExitStatus != 137 {
		t.Fatalf("end = %+v", got)
	}
	s.change(func() { one.inputOpen = false })
	ending(t, one)
	r.Wait()
	if err := r.HoldForUpdate(); err != nil {
		t.Fatal(err)
	}
	if err := r.Start(context.Background(), command("ssh_3", "true", 60)); err == nil || errors.As(err, &declined) {
		t.Fatalf("a command during an update is tried again, not declined: %v", err)
	}
	r.ReleaseUpdateHold()
	for _, odd := range []commands.Command{command("", "true", 1), command("ssh_1", "", 1), command("ssh_1", "true", 0), {Data: []byte("{")}} {
		if err := r.Start(context.Background(), odd); !errors.As(err, &declined) {
			t.Fatalf("%s: %v", odd.Data, err)
		}
	}
}

// The log is the host's: a person's command, its input and its output are not in it.
func TestTheLogHoldsNothingOfTheCommand(t *testing.T) {
	s := newSymphony(t)
	held := s.open("ssh_1", []byte("a-secret-in"))
	var logged bytes.Buffer
	r := newRunner(s)
	r.Log = log.New(&logged, "", 0)
	start(t, r, "ssh_1", "cat; echo a-secret-text", 60)
	ending(t, held)
	r.Wait()
	if !strings.Contains(logged.String(), "ssh_1 ended status=0") || strings.Contains(logged.String(), "a-secret") {
		t.Fatalf("log: %s", logged.String())
	}
}

// fakeScopes are scopes whose systemd-run and systemctl note how they were called; systemd-run becomes
// the command, as the real one does, and refuses the flags in refused.
func fakeScopes(t *testing.T, refused string) (*Scopes, func() string) {
	dir := t.TempDir()
	calls := filepath.Join(dir, "calls")
	script := func(name, text string) string {
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, []byte("#!/bin/sh\necho \""+name+" $*\" >> "+calls+"\n"+text), 0o755); err != nil {
			t.Fatal(err)
		}
		return path
	}
	return &Scopes{
			Dir:        filepath.Join(dir, "running"),
			SystemdRun: script("systemd-run", "while [ \"$1\" != -- ]; do case \"$1\" in "+refused+") exit 1;; esac; shift; done; shift; exec \"$@\"\n"),
			Systemctl:  script("systemctl", ""),
		}, func() string {
			data, _ := os.ReadFile(calls)
			return string(data)
		}
}

func TestACommandRunsInAScopeOfItsOwn(t *testing.T) {
	for _, systemd := range []struct{ refused, flags string }{
		{"none", "--scope --quiet --collect --expand-environment=no --description=Symphony host command ssh_1 --unit=symphony-host-command-ssh_1.scope -- "},
		{"--expand-environment=no", "--scope --quiet --collect --description=Symphony host command ssh_1 --unit=symphony-host-command-ssh_1.scope -- "},
	} {
		s := newSymphony(t)
		held := s.open("ssh_1", []byte("in"))
		held.inputOpen = true
		r := newRunner(s)
		scopes, calls := fakeScopes(t, systemd.refused)
		r.Scopes = scopes
		start(t, r, "ssh_1", "cat; echo $$ >&2; exit 7", 60)
		kept := filepath.Join(scopes.Dir, "ssh_1")
		for tries := 0; ; tries++ {
			if _, err := os.Stat(kept); err == nil {
				break
			} else if tries > 500 {
				t.Fatal("the running command is not kept")
			}
			time.Sleep(10 * time.Millisecond)
		}
		s.change(func() { held.inputOpen = false })
		if got := ending(t, held); got.ExitStatus != 7 || held.stdout.String() != "in" {
			t.Fatalf("end = %+v, stdout %q", got, held.stdout.String())
		}
		r.Wait()
		if !strings.Contains(calls(), "systemd-run "+systemd.flags) {
			t.Fatalf("calls: %s", calls())
		}
		if _, err := os.Stat(kept); !errors.Is(err, os.ErrNotExist) {
			t.Fatal("an ended command is still kept as running")
		}
	}
}

func TestTheGroupInAScopeEndsAsAnyOther(t *testing.T) {
	s := newSymphony(t)
	held := s.open("ssh_1", nil)
	r := newRunner(s)
	r.Scopes, _ = fakeScopes(t, "none")
	text, pids := group(t)
	start(t, r, "ssh_1", text, 60)
	running := pids()
	s.change(func() { held.stop = true })
	if got := ending(t, held); got.ExitStatus != StatusInterrupted {
		t.Fatalf("end = %+v", got)
	}
	gone(t, running)
}

func TestWithNoScopeToBeHadACommandIsTheAgentsOwnChild(t *testing.T) {
	s := newSymphony(t)
	held := s.open("ssh_1", nil)
	r := newRunner(s)
	r.Scopes, _ = fakeScopes(t, "--scope")
	start(t, r, "ssh_1", "echo ran", 60)
	if got := ending(t, held); got.ExitStatus != 0 || held.stdout.String() != "ran\n" {
		t.Fatalf("end = %+v, stdout %q", got, held.stdout.String())
	}
}

func TestACommandRunningWhenTheAgentDiedIsEndedAtItsNextStart(t *testing.T) {
	scopes, calls := fakeScopes(t, "none")
	if _, err := scopes.keep("ssh_1"); err != nil {
		t.Fatal(err)
	}
	scopes.EndLeftovers(context.Background(), log.New(io.Discard, "", 0))
	if calls() != "systemctl kill --signal=SIGKILL symphony-host-command-ssh_1.scope\n" {
		t.Fatalf("calls: %s", calls())
	}
	if entries, _ := os.ReadDir(scopes.Dir); len(entries) != 0 {
		t.Fatalf("%d still kept", len(entries))
	}
	(*Scopes)(nil).EndLeftovers(context.Background(), nil)
}
