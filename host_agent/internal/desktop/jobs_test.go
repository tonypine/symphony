//go:build !windows

package desktop

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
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

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

func newJobs(t *testing.T) (*Jobs, string) {
	t.Helper()
	dir := t.TempDir()
	return &Jobs{Lock: &Lock{Path: filepath.Join(dir, "symphony-desktop.lock"), Holder: "test"}, MaxTimeout: time.Minute}, dir
}

// A job notes when it starts and ends in log; two jobs overlapping would interleave the lines.
func noting(log, name string) Job {
	return Job{
		Argv:    []string{"/bin/sh", "-c", `echo "start $1" >> "$2"; sleep 0.3; echo "end $1" >> "$2"; echo "done $1"`, "sh", name, log},
		Timeout: 10 * time.Second,
	}
}

func TestTwoDesktopJobsRunOneAfterTheOtherUnderTheLock(t *testing.T) {
	jobs, dir := newJobs(t)
	// A second Jobs on the same lock file stands for another process on the host (QA's runner).
	other := &Jobs{Lock: &Lock{Path: jobs.Lock.Path, Holder: "qa"}, MaxTimeout: time.Minute}
	log := filepath.Join(dir, "log")

	var wait sync.WaitGroup
	results := make([]Result, 2)
	for i, runner := range []*Jobs{jobs, other} {
		wait.Add(1)
		go func() {
			defer wait.Done()
			result, err := runner.Run(context.Background(), noting(log, []string{"a", "b"}[i]))
			if err != nil {
				t.Error(err)
			}
			results[i] = result
		}()
	}
	wait.Wait()

	data, _ := os.ReadFile(log)
	lines := strings.Split(strings.TrimSpace(string(data)), "\n")
	if len(lines) != 4 || !strings.HasPrefix(lines[0], "start ") || lines[1] != "end"+lines[0][len("start"):] ||
		!strings.HasPrefix(lines[2], "start ") || lines[3] != "end"+lines[2][len("start"):] {
		t.Fatalf("the jobs overlapped: %q", lines)
	}
	if results[0].Status != 0 || results[0].Output != "done a\n" || results[1].Output != "done b\n" {
		t.Fatalf("results %+v", results)
	}
}

func TestAJobWaitsForTheLockHeldByTheCIAndQADesktopLockScript(t *testing.T) {
	script, err := filepath.Abs("../../../scripts/ci/desktop-lock.sh")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(script); err != nil {
		t.Skip("no desktop-lock.sh beside the agent")
	}
	if _, err := exec.LookPath("perl"); err != nil {
		t.Skip("no perl")
	}
	jobs, dir := newJobs(t)
	held := filepath.Join(dir, "held")
	command := exec.Command("bash", script, "--wait", "1", "--limit", "1", "--", "/bin/sh", "-c", `touch "$1"; sleep 0.6`, "sh", held)
	command.Env = append(os.Environ(), "DESKTOP_LOCK_FILE="+jobs.Lock.Path, "DESKTOP_LOCK_DIR="+dir, "GITHUB_ACTIONS=")
	if err := command.Start(); err != nil {
		t.Fatal(err)
	}
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(10 * time.Millisecond) {
		if _, err := os.Stat(held); err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the script never took the lock")
		}
	}
	began := time.Now()
	if _, err := jobs.Run(context.Background(), Job{Argv: []string{"/usr/bin/true"}, Timeout: time.Second}); err != nil {
		t.Fatal(err)
	}
	if waited := time.Since(began); waited < 300*time.Millisecond {
		t.Fatalf("the job ran beside the script's command (waited %s)", waited)
	}
	if err := command.Wait(); err != nil {
		t.Fatal(err)
	}
}

func TestAJobPastItsTimeoutIsStoppedAndAnswers124(t *testing.T) {
	jobs, _ := newJobs(t)
	began := time.Now()
	result, err := jobs.Run(context.Background(), Job{Argv: []string{"/bin/sh", "-c", "echo before; sleep 5"}, Timeout: 200 * time.Millisecond})
	if err != nil {
		t.Fatal(err)
	}
	if result.Status != 124 || !result.TimedOut || result.Output != "before\n" || time.Since(began) > 3*time.Second {
		t.Fatalf("result %+v after %s", result, time.Since(began))
	}
	// The lock was given back.
	if _, err := jobs.Run(context.Background(), Job{Argv: []string{"/usr/bin/true"}, Timeout: time.Second}); err != nil {
		t.Fatal(err)
	}
}

func TestAJobsStatusAndTheTailOfItsOutputComeBack(t *testing.T) {
	jobs, _ := newJobs(t)
	jobs.MaxOutput = 8
	result, err := jobs.Run(context.Background(), Job{Argv: []string{"/bin/sh", "-c", "printf 0123456789abcdef; echo err >&2; exit 3"}, Timeout: time.Second})
	if err != nil {
		t.Fatal(err)
	}
	if result.Status != 3 || result.Output != "cdeferr\n" {
		t.Fatalf("result %+v", result)
	}
	if _, err := jobs.Run(context.Background(), Job{Argv: []string{"/nowhere/at-all"}, Timeout: time.Second}); err == nil {
		t.Fatal("a job that cannot start answered")
	}
}

func TestAJobWaitingForTheLockEndsWithItsContext(t *testing.T) {
	jobs, _ := newJobs(t)
	release, err := jobs.Lock.Take(context.Background(), manifest.DesktopTurn{})
	if err != nil {
		t.Fatal(err)
	}
	defer release()
	holder, _ := os.ReadFile(jobs.Lock.Path)
	if !strings.Contains(string(holder), "runner=test\n") || strings.Contains(string(holder), "pgid=") {
		t.Fatalf("holder %q", holder)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()
	if _, err := jobs.Run(ctx, Job{Argv: []string{"/usr/bin/true"}, Timeout: time.Second}); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("err %v", err)
	}
}

func TestPostRunDesktopRunsThePreparedJob(t *testing.T) {
	jobs, _ := newJobs(t)
	var asked Request
	handler := Handler(jobs, func(request Request) (Job, error) {
		asked = request
		if request.Cwd != "/Users/symphony-run-x/repo" {
			return Job{}, errors.New("the cwd is outside the sandbox")
		}
		return Job{Argv: append([]string{"/bin/echo"}, request.Argv...), Timeout: request.TimeoutDuration()}, nil
	})

	post := func(path, body string) *httptest.ResponseRecorder {
		recorder := httptest.NewRecorder()
		handler.ServeHTTP(recorder, httptest.NewRequest(http.MethodPost, path, bytes.NewBufferString(body)))
		return recorder
	}
	ok := post("/run/desktop", `{"argv":["xcodebuild","test"],"cwd":"/Users/symphony-run-x/repo","timeout":60}`)
	var result Result
	if ok.Code != http.StatusOK || json.Unmarshal(ok.Body.Bytes(), &result) != nil || result.Output != "xcodebuild test\n" || result.Status != 0 {
		t.Fatalf("ok %d %s", ok.Code, ok.Body)
	}
	if asked.TimeoutDuration() != time.Minute {
		t.Fatalf("timeout %s", asked.TimeoutDuration())
	}
	for _, refused := range []struct {
		path, body string
		code       int
	}{
		{"/run/desktop", `{"argv":["x"],"cwd":"/etc","timeout":60}`, http.StatusUnprocessableEntity},
		{"/run/desktop", `{"argv":[],"cwd":"/Users/symphony-run-x/repo","timeout":60}`, http.StatusUnprocessableEntity},
		{"/run/desktop", `{"argv":["x"],"cwd":"/Users/symphony-run-x/repo","timeout":0}`, http.StatusUnprocessableEntity},
		{"/run/desktop", `{not json`, http.StatusBadRequest},
		{"/run/other", `{}`, http.StatusNotFound},
	} {
		if got := post(refused.path, refused.body); got.Code != refused.code {
			t.Fatalf("%s %s: %d %s", refused.path, refused.body, got.Code, got.Body)
		}
	}
	recorder := httptest.NewRecorder()
	handler.ServeHTTP(recorder, httptest.NewRequest(http.MethodGet, "/run/desktop", nil))
	if recorder.Code != http.StatusMethodNotAllowed {
		t.Fatalf("GET %d", recorder.Code)
	}
}

func TestATimeoutAboveTheMostIsCut(t *testing.T) {
	jobs, _ := newJobs(t)
	jobs.MaxTimeout = 200 * time.Millisecond
	began := time.Now()
	result, err := jobs.Run(context.Background(), Job{Argv: []string{"/bin/sleep", "5"}, Timeout: time.Hour})
	if err != nil || result.Status != 124 || time.Since(began) > 3*time.Second {
		t.Fatalf("result %+v %v after %s", result, err, time.Since(began))
	}
}

// A job whose group ended on TERM is never sent the delayed KILL: its group's number may be
// another's by then.
func TestAGroupThatEndedIsNotKilledLater(t *testing.T) {
	jobs, _ := newJobs(t)
	var mu sync.Mutex
	var signals []string
	previousSignal, previousGrace := signalGroup, stopGrace
	t.Cleanup(func() { signalGroup, stopGrace = previousSignal, previousGrace })
	stopGrace = 100 * time.Millisecond
	signalGroup = func(pgid int, signal syscall.Signal) {
		mu.Lock()
		signals = append(signals, signal.String())
		mu.Unlock()
		_ = syscall.Kill(-pgid, signal)
	}
	result, err := jobs.Run(context.Background(), Job{Argv: []string{"/bin/sleep", "10"}, Timeout: 100 * time.Millisecond})
	if err != nil || !result.TimedOut {
		t.Fatalf("%+v %v", result, err)
	}
	time.Sleep(3 * stopGrace)
	mu.Lock()
	defer mu.Unlock()
	if strings.Join(signals, ",") != "terminated" {
		t.Fatalf("signals %v", signals)
	}
}

// The agent makes the lock file at start, readable by all, so a QA pass that is not root takes it
// too; one there is kept.
func TestEnsureMakesTheLockFileReadableByAll(t *testing.T) {
	path := filepath.Join(t.TempDir(), "symphony-desktop.lock")
	previous := syscall.Umask(0o077)
	defer syscall.Umask(previous)
	lock := &Lock{Path: path}
	if err := lock.Ensure(); err != nil {
		t.Fatal(err)
	}
	if info, err := os.Stat(path); err != nil || info.Mode().Perm() != 0o644 {
		t.Fatalf("%v %v", info, err)
	}
	_ = os.WriteFile(path, []byte("runner=qa\n"), 0o644)
	if err := lock.Ensure(); err != nil {
		t.Fatal(err)
	}
	if text, _ := os.ReadFile(path); string(text) != "runner=qa\n" {
		t.Fatalf("lock file rewritten: %q", text)
	}
}

// A job answers before what it runs after its end (Job.Home): its home's hand-back, which no one waits for. Its home's
// note opens its output. A home that is not free by the job's Wait leaves the job busy, the desktop untaken.
func TestAJobAnswersBeforeItsHomeIsHandedBackAndWaitsForItsHome(t *testing.T) {
	jobs, _ := newJobs(t)
	handedBack, handing := make(chan struct{}), make(chan struct{})
	job := Job{Argv: []string{"/bin/echo", "ran"}, Timeout: 10 * time.Second}
	job.Home = func(context.Context) (func(), string, error) {
		return func() {
			close(handing)
			<-handedBack
		}, "the last hand-back stopped at its bound", nil
	}
	result, err := jobs.Run(context.Background(), job)
	if err != nil || result.Output != "the last hand-back stopped at its bound\nran\n" {
		t.Fatalf("%+v %v", result, err)
	}
	<-handing
	drained := make(chan struct{})
	go func() {
		jobs.Drain()
		close(drained)
	}()
	select {
	case <-drained:
		t.Fatal("drained before the hand-back ended")
	case <-time.After(100 * time.Millisecond):
	}
	close(handedBack)
	<-drained

	job.Wait = 100 * time.Millisecond
	job.Home = func(ctx context.Context) (func(), string, error) {
		<-ctx.Done()
		return nil, "", ctx.Err()
	}
	if _, err := jobs.Run(context.Background(), job); !errors.Is(err, ErrBusy) {
		t.Fatalf("err %v", err)
	}
}

// What a job may reach is opened only while it holds the lock, and closed before the lock is given
// back; a job whose opening fails does not run.
func TestAJobsFoldersAreOpenOnlyWhileItHoldsTheLock(t *testing.T) {
	jobs, dir := newJobs(t)
	log := filepath.Join(dir, "log")
	note := func(line string) {
		file, _ := os.OpenFile(log, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
		defer file.Close()
		holder, _ := os.ReadFile(jobs.Lock.Path)
		_, _ = file.WriteString(line + " held=" + strconv.FormatBool(strings.Contains(string(holder), "runner=test")) + "\n")
	}
	job := Job{Argv: []string{"/bin/sh", "-c", `echo "ran held=yes" >> "$1"`, "sh", log}, Timeout: 10 * time.Second}
	job.Open = func() (func(), error) {
		note("open")
		return func() { note("close") }, nil
	}
	// The home is taken before the lock; what the job leaves that needs no desktop runs once the lock is given back.
	job.Home = func(context.Context) (func(), string, error) {
		note("home")
		return func() { note("after") }, "", nil
	}
	if result, err := jobs.Run(context.Background(), job); err != nil || result.Status != 0 {
		t.Fatalf("%+v %v", result, err)
	}
	jobs.Drain()
	data, _ := os.ReadFile(log)
	if string(data) != "home held=false\nopen held=true\nran held=yes\nclose held=true\nafter held=false\n" {
		t.Fatalf("log %q", data)
	}
	// The lock is free again.
	if release, err := jobs.Lock.Take(context.Background(), manifest.DesktopTurn{}); err != nil {
		t.Fatal(err)
	} else {
		release()
	}

	_ = os.Remove(log)
	job.Open = func() (func(), error) { return nil, errors.New("chmod: refused") }
	if _, err := jobs.Run(context.Background(), job); err == nil || err.Error() != "the desktop job's folders could not be opened to it: chmod: refused" {
		t.Fatalf("err %v", err)
	}
	jobs.Drain()
	if data, _ := os.ReadFile(log); string(data) != "home held=false\nafter held=false\n" {
		t.Fatalf("a job whose folders could not be opened: %q", data)
	}
}

// A job's build runs before the job waits for the lock, with its own environment, while another
// holds the desktop: only the command waits. Its output comes first, and the command gets what is
// left of the timeout.
func TestAJobsBuildRunsOutsideTheLockBeforeItsCommand(t *testing.T) {
	jobs, dir := newJobs(t)
	release, err := jobs.Lock.Take(context.Background(), manifest.DesktopTurn{})
	if err != nil {
		t.Fatal(err)
	}
	built := filepath.Join(dir, "built")
	answered := make(chan Result, 1)
	go func() {
		result, err := jobs.Run(context.Background(), Job{
			Build:    []string{"/bin/sh", "-c", `echo "build $PHASE"; touch "$1"`, "sh", built},
			BuildEnv: []string{"PHASE=b"},
			Argv:     []string{"/bin/sh", "-c", `echo "test $PHASE"`},
			Env:      []string{"PHASE=t"},
			Timeout:  10 * time.Second,
		})
		if err != nil {
			t.Error(err)
		}
		answered <- result
	}()
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(10 * time.Millisecond) {
		if _, err := os.Stat(built); err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the build waited for the lock")
		}
	}
	select {
	case result := <-answered:
		t.Fatalf("the command ran while the lock was held: %+v", result)
	case <-time.After(300 * time.Millisecond):
	}
	release()
	if result := <-answered; result.Status != 0 || result.Output != "build b\ntest t\n" {
		t.Fatalf("result %+v", result)
	}
}

// A build that fails, or uses the whole timeout, is the job's result: the command never runs, and
// the lock is never taken.
func TestAJobWhoseBuildFailsOrRunsPastTheTimeoutRunsNoCommand(t *testing.T) {
	jobs, dir := newJobs(t)
	ran := filepath.Join(dir, "ran")
	release, err := jobs.Lock.Take(context.Background(), manifest.DesktopTurn{})
	if err != nil {
		t.Fatal(err)
	}
	defer release()
	command := []string{"/usr/bin/touch", ran}
	for _, c := range []struct {
		build    string
		timeout  time.Duration
		status   int
		timedOut bool
	}{
		{"echo broken; exit 65", 10 * time.Second, 65, false},
		{"sleep 5", 200 * time.Millisecond, 124, true},
	} {
		result, err := jobs.Run(context.Background(), Job{Build: []string{"/bin/sh", "-c", c.build}, Argv: command, Timeout: c.timeout})
		if err != nil || result.Status != c.status || result.TimedOut != c.timedOut {
			t.Fatalf("%s: %+v %v", c.build, result, err)
		}
	}
	if _, err := os.Stat(ran); err == nil {
		t.Fatal("the command ran")
	}
}

// What the build made completes the command before it runs; a build that made nothing to run fails
// the job with why, and the command never runs.
func TestAJobsCommandIsCompletedByWhatItsBuildMade(t *testing.T) {
	jobs, _ := newJobs(t)
	job := Job{
		Build:   []string{"/bin/sh", "-c", "echo built"},
		Argv:    []string{"/bin/echo", "run"},
		Built:   func(argv []string) ([]string, error) { return append(argv, "made"), nil },
		Timeout: 10 * time.Second,
	}
	if result, err := jobs.Run(context.Background(), job); err != nil || result.Status != 0 || result.Output != "built\nrun made\n" {
		t.Fatalf("%+v %v", result, err)
	}
	job.Built = func([]string) ([]string, error) { return nil, errors.New("no run file") }
	if result, err := jobs.Run(context.Background(), job); err != nil || result.Status != 1 || result.Output != "built\n\nthe build made nothing to run: no run file\n" {
		t.Fatalf("%+v %v", result, err)
	}
}
