package agent

import (
	"context"
	"errors"
	"reflect"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// fakeClock is a clock the tests move by hand.
type fakeClock struct {
	mu  sync.Mutex
	now time.Time
}

func (c *fakeClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

func (c *fakeClock) advance(by time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.now = c.now.Add(by)
}

// stepStates are steps as "<step> <state>", with their bytes while they run.
func stepStates(steps []manifest.SetupStep) []string {
	states := make([]string, 0, len(steps))
	for _, step := range steps {
		state := step.Step + " " + step.State
		if step.BytesTotal > 0 {
			state += " " + time.Duration(step.BytesDone).String()
		}
		states = append(states, state)
	}
	return states
}

func reportedSteps(t *testing.T, runs *Runs, runID string) []manifest.SetupStep {
	t.Helper()
	for _, run := range runs.Reported(context.Background(), time.Now()) {
		if run.RunID == runID {
			return run.SetupSteps
		}
	}
	return nil
}

func TestARunsStartReportsEachSetupStepAsItBeginsAndEndsAndWhatWasCached(t *testing.T) {
	runs, driver, _, _ := newRuns(t, t.TempDir())
	clock := &fakeClock{now: time.Date(2026, 12, 9, 10, 0, 0, 0, time.UTC)}
	runs.Now = clock.Now
	changed := 0
	runs.Changed = func() { changed++ }
	driver.imageMissing = true
	runs.PullCredential = func(context.Context, string) (sandbox.RegistryCredential, error) {
		return sandbox.RegistryCredential{Username: "u", Token: "fake"}, nil
	}
	if err := runs.Handle(context.Background(), start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	steps := reportedSteps(t, runs, "run-1")
	want := []string{
		"Download the runner done", "Get Claude Code done", "Get the pull credential done", "Pull the run image done",
		"Create the sandbox done", "Start the runner running",
	}
	if !reflect.DeepEqual(stepStates(steps), want) {
		t.Fatalf("steps %v", stepStates(steps))
	}
	if steps[0].StartedAt != "2026-12-09T10:00:00Z" || steps[0].EndedAt != "2026-12-09T10:00:00Z" {
		t.Fatalf("times %+v", steps[0])
	}
	// Each step's beginning and end is reported at once.
	if changed != 11 {
		t.Fatalf("changed %d times", changed)
	}

	// The next run of the ticket finds the runner, Claude Code and the image cached.
	driver.imageMissing, driver.state = false, sandbox.StateIdle
	if err := runs.Handle(context.Background(), start(t, "run-2", secondRunSpec)); err != nil {
		t.Fatal(err)
	}
	want = []string{"Download the runner cached", "Get Claude Code cached", "Pull the run image cached", "Create the sandbox done", "Start the runner running"}
	if got := stepStates(reportedSteps(t, runs, "run-2")); !reflect.DeepEqual(got, want) {
		t.Fatalf("cached steps %v", got)
	}

	// A report that carried a started run's steps drops them; a run still starting keeps its own.
	runs.SetupStepsReported()
	if steps := reportedSteps(t, runs, "run-2"); steps != nil {
		t.Fatalf("steps kept after the report: %v", steps)
	}
}

func TestAPullsProgressIsReportedAtMostOnceASecondAndItsEndAtOnce(t *testing.T) {
	runs, _, _, _ := newRuns(t, t.TempDir())
	clock := &fakeClock{now: time.Date(2026, 12, 9, 10, 0, 0, 0, time.UTC)}
	runs.Now = clock.Now
	steps := runSteps{runs: runs, runID: "run-1"}
	runs.markStarting("run-1", "formbricks-SY-1")
	changed := 0
	runs.Changed = func() { changed++ }

	steps.Begin(sandbox.StepPullImage)
	steps.Progress(sandbox.StepPullImage, 10, 100)
	steps.Progress(sandbox.StepPullImage, 20, 100)
	clock.advance(ProgressInterval)
	steps.Progress(sandbox.StepPullImage, 30, 100)
	steps.Progress(sandbox.StepPullImage, 100, 100)
	steps.Progress("Not running", 1, 2)
	if changed != 4 {
		t.Fatalf("changed %d times, want the begin, the first progress, one a second later and the last", changed)
	}
	got := reportedSteps(t, runs, "run-1")
	if len(got) != 1 || got[0].BytesDone != 100 || got[0].BytesTotal != 100 || got[0].State != manifest.StepRunning {
		t.Fatalf("steps %+v", got)
	}
	steps.End(sandbox.StepPullImage, nil)
	steps.End(sandbox.StepPullImage, nil)
	got = reportedSteps(t, runs, "run-1")
	if got[0].State != manifest.StepDone || got[0].BytesTotal != 0 || changed != 5 {
		t.Fatalf("steps %+v, changed %d", got, changed)
	}
}

func TestAStartThatFailsInAStepDeclinesNamingIt(t *testing.T) {
	runs, driver, _, _ := newRuns(t, t.TempDir())
	driver.imageMissing = true
	driver.pullProgress = []int64{40}
	driver.pullFails = errors.New("pulling run:abc: no space left on device")
	runs.PullCredential = func(context.Context, string) (sandbox.RegistryCredential, error) {
		return sandbox.RegistryCredential{Username: "u", Token: "fake"}, nil
	}
	err := runs.Handle(context.Background(), start(t, "run-1", runSpec))
	var declined *commands.Declined
	if !errors.As(err, &declined) || declined.Step != sandbox.StepPullImage || declined.Permanent {
		t.Fatalf("err %#v", err)
	}
	// A start that failed is never reported again: its steps are gone.
	if steps := reportedSteps(t, runs, "run-1"); steps != nil {
		t.Fatalf("steps %v", steps)
	}

	// A failure outside any step's own end (the runner's start) fails the step that was running.
	runs2, driver2, _, _ := newRuns(t, t.TempDir())
	driver2.startFails = errors.New("exec: no such file")
	err = runs2.Handle(context.Background(), start(t, "run-1", runSpec))
	if !errors.As(err, &declined) || declined.Step != sandbox.StepStartRunner {
		t.Fatalf("err %#v", err)
	}

	// A failure before any step names none.
	runs3, driver3, _, _ := newRuns(t, t.TempDir())
	driver3.platformFails = errors.New("down")
	err = runs3.Handle(context.Background(), start(t, "run-1", runSpec))
	if !errors.As(err, &declined) || declined.Step != "" {
		t.Fatalf("err %#v", err)
	}
}

func TestAFetchThatFailsBeforeDownloadingFailsItsStep(t *testing.T) {
	runs, _, _, _ := newRuns(t, t.TempDir())
	steps := runSteps{runs: runs, runID: "run-1"}
	ctx := sandbox.WithSetupSteps(context.Background(), steps)
	runs.markStarting("run-1", "formbricks-SY-1")
	err := fetchStep(ctx, sandbox.StepDownloadRunner, nil, func(runnerrelease.Download) error { return errors.New("bad tree") })
	if err == nil {
		t.Fatal("no error")
	}
	if got := stepStates(reportedSteps(t, runs, "run-1")); !reflect.DeepEqual(got, []string{"Download the runner failed"}) {
		t.Fatalf("steps %v", got)
	}
}
