package jobvm

import (
	"context"
	"log"
	"os"
	"os/exec"
	"path/filepath"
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
// the set-up's copy of this build and softnet installed. The job copy it made is kept, as the agent keeps it.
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
	runScript := "#!/bin/sh\necho \"slot $SYMPHONY_RUNNER_SLOT, cache $SYMPHONY_CI_CACHE\"\n" +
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
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("still running: %+v", found)
		}
	}
}

// trialLog is the test's log as a writer.
type trialLog struct{ t *testing.T }

func (l trialLog) Write(text []byte) (int, error) {
	l.t.Log(string(text))
	return len(text), nil
}
