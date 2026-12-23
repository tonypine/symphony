package jobvm

import (
	"context"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/tart"
)

// A trial runs a real job VM on this Mac the way the machine's agent runs one. It makes the job copy first when the Mac
// has none (from the set-up's copy, which must be there: the copy of this build's set-up, made with a host VM), with this
// test's own program as the job starter, then the clone of the job copy, tart run behind softnet's fence with a cache disk
// made on the Mac, the desktop user at the desktop by itself, the fence checked from inside, and a runner in slot 1
// through the real launchd job in the desktop session. Its runner is no GitHub runner: a run.sh that
// prints the line GitHub's prints as it takes a job, and ends with 0. List says it runs, then that it ended having taken a
// job; Remove takes the runner and the VM away. Skipped unless SYMPHONY_TRIAL_JOB_VM=1: it needs a free macOS VM slot,
// the set-up's copy of this build and softnet installed. The job copy it made holds the stand-in for GitHub's program, so
// it is deleted at the end: the agent must never find it.
//
// SYMPHONY_TRIAL_TART is tart's path when it is not Homebrew's.
//
//	SYMPHONY_TRIAL_JOB_VM=1 go test -count=1 -timeout 1h -v -run TestTrialRunsAJobVM ./internal/jobvm
func TestTrialRunsAJobVM(t *testing.T) {
	if os.Getenv("SYMPHONY_TRIAL_JOB_VM") != "1" {
		t.Skip("a trial's helper: set SYMPHONY_TRIAL_JOB_VM=1")
	}
	tartPath := os.Getenv("SYMPHONY_TRIAL_TART")
	if tartPath == "" {
		tartPath = "/opt/homebrew/bin/tart"
	}
	program := filepath.Join(t.TempDir(), "program")
	if err := os.MkdirAll(program, 0o755); err != nil {
		t.Fatal(err)
	}
	runScript := "#!/bin/sh\necho \"slot $SYMPHONY_RUNNER_SLOT, cache $SYMPHONY_BUILD_STORE\"\n" +
		"[ -n \"$ACTIONS_RUNNER_INPUT_JITCONFIG\" ] || { echo 'no configuration'; exit 3; }\n" +
		"echo \"$(date -u '+%Y-%m-%d %H:%M:%SZ'): Running job: trial\"\nsleep 20\nexit 0\n"
	if err := os.WriteFile(filepath.Join(program, "run.sh"), []byte(runScript), 0o755); err != nil {
		t.Fatal(err)
	}
	m := New(t.TempDir(), tartPath, tart.Image, log.New(trialLog{t}, "", 0))
	m.Program = func(context.Context) (string, error) { return program, nil }
	m.Settings = func() Settings { return Settings{CPUs: 4, MemoryMB: 4096, Slots: 1, CacheGB: 10} }
	// The job starter is the agent's program, built from this tree: the test's own program is no job starter.
	m.AgentProgram = filepath.Join(t.TempDir(), "symphony-agent")
	build := exec.Command("go", "build", "-o", m.AgentProgram, "./cmd/symphony-agent")
	build.Dir, build.Env = filepath.Join("..", ".."), append(os.Environ(), "GOOS=darwin", "GOARCH=arm64", "CGO_ENABLED=0")
	if said, err := build.CombinedOutput(); err != nil {
		t.Fatalf("building the agent: %v: %s", err, said)
	}
	ctx := context.Background()
	started := time.Now()
	t.Cleanup(func() {
		if said, err := exec.Command(tartPath, "delete", m.jobCopyName()).CombinedOutput(); err != nil {
			t.Errorf("the job copy with the stand-in program is left: %v: %s", err, said)
		}
	})
	m.Recover(ctx)
	for deadline := time.Now().Add(time.Hour); ; time.Sleep(10 * time.Second) {
		err := m.Ready(ctx)
		if err == nil {
			break
		}
		if err.Error() != makingCopy || time.Now().After(deadline) {
			t.Fatal(err)
		}
	}
	t.Logf("%5.1f min  the job copy %s is there", time.Since(started).Minutes(), m.jobCopyName())
	defer func() {
		if err := m.Remove(context.Background(), "trial_1"); err != nil {
			t.Error(err)
		}
		vms, err := m.localVMs(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		if _, there := vms[NamePrefix+"trial-job-vm"]; there {
			t.Error("the job VM is left")
		}
	}()
	// Symphony keeps the repository's job VM: it has jobs to come.
	m.Keep([]string{"trial-job-vm"}, time.Now())
	if err := m.Start(ctx, start("trial_1", "trial-job-vm")); err != nil {
		t.Fatal(err)
	}
	t.Logf("%5.1f min  the runner started", time.Since(started).Minutes())
	sawRunning := false
	for deadline := time.Now().Add(5 * time.Minute); ; time.Sleep(2 * time.Second) {
		found, there := listed(t, m, "trial_1")
		if !there {
			t.Fatal("the runner is not listed")
		}
		sawRunning = sawRunning || found.Running
		// Before launchd spawned it, its job is loaded and not running, with no status yet: 137 until it ran.
		if !found.Running && (sawRunning || found.Status != 137) {
			if !sawRunning || found.Status != 0 || !found.TookJob {
				t.Fatalf("it ended (seen running: %t): %+v", sawRunning, found)
			}
			t.Logf("%5.1f min  it ended: %q", time.Since(started).Minutes(), found.Output)
			trialGuest(t, m, NamePrefix+"trial-job-vm")
			trialKept(t, m)
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("still running: %+v", found)
		}
	}
}

// trialKept checks that the next runner, started right after the first was removed, starts in the same job VM while
// Symphony keeps it, and that the VM goes once Symphony keeps it no more.
func trialKept(t *testing.T, m *Machine) {
	t.Helper()
	ctx := context.Background()
	m.mu.Lock()
	first := m.vm
	m.mu.Unlock()
	if err := m.Remove(ctx, "trial_1"); err != nil {
		t.Fatal(err)
	}
	if err := m.Start(ctx, start("trial_2", "trial-job-vm")); err != nil {
		t.Fatal(err)
	}
	m.mu.Lock()
	same := m.vm == first
	m.mu.Unlock()
	if !same {
		t.Fatal("the next runner started in another job VM")
	}
	if err := m.Remove(ctx, "trial_2"); err != nil {
		t.Fatal(err)
	}
	m.Keep([]string{}, time.Now())
	vms, err := m.localVMs(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if _, there := vms[NamePrefix+"trial-job-vm"]; there {
		t.Fatal("the job VM is kept once Symphony keeps it no more")
	}
}

// trialGuest checks, in job VM name, what the job copy's recipe is for: its desktop user reaches github.com:443 (no packet
// filter of Symphony's is left), and the guest agent leaks no descriptor per exec (0.14.1 leaked one, and after some 250
// execs nothing ran): 400 execs, then a shell's open descriptors are counted.
func trialGuest(t *testing.T, m *Machine, name string) {
	t.Helper()
	ctx := context.Background()
	if said, err := m.Run.Run(ctx, nil, m.Tart, "exec", name, "/usr/bin/sudo", "-n", "-u", DesktopUser,
		"/usr/bin/nc", "-z", "-v", "-G", "5", "-w", "5", "github.com", "443"); err != nil {
		t.Fatalf("as %s, the job VM does not reach github.com:443: %v: %s", DesktopUser, err, said)
	}
	for at := range 400 {
		if _, err := m.Run.Run(ctx, nil, m.Tart, "exec", name, "/usr/bin/true"); err != nil {
			t.Fatalf("exec %d of 400: %v", at+1, err)
		}
	}
	said, err := m.Run.Run(ctx, nil, m.Tart, "exec", name, "/bin/sh", "-c", "ls /dev/fd | wc -l")
	if err != nil {
		t.Fatal(err)
	}
	open, err := strconv.Atoi(strings.TrimSpace(said))
	if err != nil || open > 20 {
		t.Fatalf("after 400 execs a shell in the job VM starts with %q open descriptors (at most 20): %v", strings.TrimSpace(said), err)
	}
	t.Logf("after 400 execs a shell starts with %d open descriptors", open)
}

// trialLog is the test's log as a writer.
type trialLog struct{ t *testing.T }

func (l trialLog) Write(text []byte) (int, error) {
	l.t.Log(string(text))
	return len(text), nil
}

// A trial with GitHub's own runner: the job copy as the agent makes it (GitHub's program fetched and checked), a job VM of 8
// cores and 6 GB, and a runner started with a real one-job configuration, read from the file SYMPHONY_TRIAL_JITCONFIG names
// (made by hand for a runner whose labels a throwaway workflow asks for; it is a secret and is never printed). It ends once
// the runner took its job and ended by itself, and the job VM is gone. The job copy is kept: it is the agent's own.
//
//	SYMPHONY_TRIAL_JITCONFIG=<file> go test -count=1 -timeout 1h -v -run TestTrialRunsGitHubsRunner ./internal/jobvm
func TestTrialRunsGitHubsRunner(t *testing.T) {
	file := os.Getenv("SYMPHONY_TRIAL_JITCONFIG")
	if file == "" {
		t.Skip("a trial's helper: set SYMPHONY_TRIAL_JITCONFIG")
	}
	configuration, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	tartPath := os.Getenv("SYMPHONY_TRIAL_TART")
	if tartPath == "" {
		tartPath = "/opt/homebrew/bin/tart"
	}
	dir := os.Getenv("SYMPHONY_TRIAL_DIR")
	if dir == "" {
		dir = t.TempDir()
	}
	m := New(dir, tartPath, tart.Image, log.New(trialLog{t}, "", 0))
	m.AgentProgram = filepath.Join(t.TempDir(), "symphony-agent")
	build := exec.Command("go", "build", "-o", m.AgentProgram, "./cmd/symphony-agent")
	build.Dir, build.Env = filepath.Join("..", ".."), append(os.Environ(), "GOOS=darwin", "GOARCH=arm64", "CGO_ENABLED=0")
	if said, err := build.CombinedOutput(); err != nil {
		t.Fatalf("building the agent: %v: %s", err, said)
	}
	ctx := context.Background()
	started := time.Now()
	m.Recover(ctx)
	for deadline := time.Now().Add(time.Hour); ; time.Sleep(10 * time.Second) {
		err := m.Ready(ctx)
		if err == nil {
			break
		}
		if err.Error() != makingCopy || time.Now().After(deadline) {
			t.Fatal(err)
		}
	}
	t.Logf("%5.1f min  the job copy %s is there", time.Since(started).Minutes(), m.jobCopyName())
	defer func() {
		if err := m.Remove(context.Background(), "trial_real"); err != nil {
			t.Error(err)
		}
		vms, err := m.localVMs(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		if _, there := vms[NamePrefix+"trial-real"]; there {
			t.Error("the job VM is left")
		}
	}()
	// As a Symphony that names no job VM to keep: the VM goes with its last runner.
	m.Keep(nil, time.Now())
	begin := start("trial_real", "trial-real")
	begin.Configuration = string(configuration)
	if err := m.Start(ctx, begin); err != nil {
		t.Fatal(err)
	}
	t.Logf("%5.1f min  the runner started", time.Since(started).Minutes())
	sawRunning, tookJob := false, false
	for deadline := time.Now().Add(30 * time.Minute); ; time.Sleep(5 * time.Second) {
		found, there := listed(t, m, "trial_real")
		if !there {
			t.Fatal("the runner is not listed")
		}
		if found.TookJob && !tookJob {
			tookJob = true
			t.Logf("%5.1f min  it took a job", time.Since(started).Minutes())
		}
		sawRunning = sawRunning || found.Running
		if !found.Running && (sawRunning || found.Status != 137) {
			t.Logf("%5.1f min  it ended with %d: %q", time.Since(started).Minutes(), found.Status, found.Output)
			if !sawRunning || found.Status != 0 || !found.TookJob {
				t.Fatalf("it ended (seen running: %t): status %d, took a job: %t", sawRunning, found.Status, found.TookJob)
			}
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("still running: status %d, took a job: %t", found.Status, found.TookJob)
		}
	}
}
