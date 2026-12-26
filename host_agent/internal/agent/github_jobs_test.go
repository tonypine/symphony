package agent

import (
	"context"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/githubrunner"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/selfupdate"
)

// jobs is where a host runs GitHub jobs, held in memory.
type jobs struct {
	mu      sync.Mutex
	runners map[string]githubrunner.Found
	started []githubrunner.Start
}

func (j *jobs) Ready(context.Context) error { return nil }

func (j *jobs) Start(_ context.Context, start githubrunner.Start) error {
	j.put(githubrunner.Found{ID: start.ID, Running: true})
	j.mu.Lock()
	defer j.mu.Unlock()
	j.started = append(j.started, start)
	return nil
}

func (j *jobs) List(context.Context) ([]githubrunner.Found, error) {
	j.mu.Lock()
	defer j.mu.Unlock()
	found := []githubrunner.Found{}
	for _, runner := range j.runners {
		found = append(found, runner)
	}
	return found, nil
}

func (j *jobs) AwaitEnd(ctx context.Context, id string) error {
	for ctx.Err() == nil {
		j.mu.Lock()
		running := j.runners[id].Running
		j.mu.Unlock()
		if !running {
			return nil
		}
		time.Sleep(time.Millisecond)
	}
	return ctx.Err()
}

func (j *jobs) Remove(_ context.Context, id string) error {
	j.mu.Lock()
	defer j.mu.Unlock()
	delete(j.runners, id)
	return nil
}

func (j *jobs) put(runner githubrunner.Found) {
	j.mu.Lock()
	defer j.mu.Unlock()
	if j.runners == nil {
		j.runners = map[string]githubrunner.Found{}
	}
	j.runners[runner.ID] = runner
}

// From Symphony's command to the runner's end: it starts with the configuration Symphony gives for it, every report says how it
// stands, and once Symphony took the report of its end it is removed.
func TestAGitHubRunnerStartsFromTheCommandStreamAndTheReportsSayHowItStands(t *testing.T) {
	start := "id: 41\nevent: github_runner.start\ndata: {\"id\":41,\"type\":\"github_runner.start\",\"runner_id\":\"rnr_1\",\"repository\":\"greet\"}\n\n"
	fake := &symphony{manifest: oneProject, commands: start}
	a, logs := setup(t, fake, &docker{ps: `{"Service":"redis","State":"running","Health":"healthy"}`})
	a.Sandboxes, a.Runners, a.MaxSlots, a.HostKind = &sandboxes{}, cachedRunner(t), 4, "linux"
	machine := &jobs{}
	a.GitHubJobs = machine
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- a.Run(ctx) }()

	// reported waits for a report whose runners are wanted.
	reported := func(what string, wanted func([]manifest.GitHubRunner) bool) {
		t.Helper()
		for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(5 * time.Millisecond) {
			fake.mu.Lock()
			var last manifest.Report
			if len(fake.reports) > 0 {
				last = fake.reports[len(fake.reports)-1]
			}
			fake.mu.Unlock()
			if last.GitHubRunner != nil && last.GitHubRunner.Ready && last.GitHubRunners != nil && wanted(last.GitHubRunners) {
				return
			}
			if time.Now().After(deadline) {
				t.Fatalf("%s: last report %+v, logs %q", what, last.GitHubRunners, logs.String())
			}
		}
	}
	reported("running", func(runners []manifest.GitHubRunner) bool {
		return len(runners) == 1 && runners[0].ID == "rnr_1" && runners[0].State == manifest.GitHubRunnerRunning
	})
	machine.put(githubrunner.Found{ID: "rnr_1", Output: "the job is done"})
	reported("gone", func(runners []manifest.GitHubRunner) bool { return len(runners) == 0 })
	cancel()
	if err := <-done; err != nil {
		t.Fatal(err)
	}

	if len(machine.started) != 1 || machine.started[0].Configuration != "works-once" || machine.started[0].Repository != "greet" {
		t.Fatalf("%d started", len(machine.started))
	}
	fake.mu.Lock()
	defer fake.mu.Unlock()
	ended := false
	for _, report := range fake.reports {
		for _, runner := range report.GitHubRunners {
			ended = ended || runner.State == manifest.GitHubRunnerEnded && !runner.Broke && runner.Output == "the job is done"
		}
	}
	if !ended || len(fake.acks) != 1 {
		t.Fatalf("ended %t, acks %v", ended, fake.acks)
	}
	if strings.Contains(logs.String(), "works-once") {
		t.Fatal("the configuration is in the log")
	}
}

func TestAHostThatRunsNoGitHubJobsDeclinesOneAndReportsNone(t *testing.T) {
	a, _, _, _, _ := updating(t)
	err := a.handleHostCommand(context.Background(), command(t, map[string]any{"id": 7, "type": githubrunner.StartType, "runner_id": "rnr_1", "repository": "greet"}))
	if !declined(err) || !strings.Contains(err.Error(), "this host runs no GitHub jobs") {
		t.Fatalf("err = %v", err)
	}
}

func TestAGitHubJobHoldsTheUpdateAndAnUpdateThatFailsLetsRunnersStartAgain(t *testing.T) {
	a, runs, driver, _, _ := updating(t)
	machine := &jobs{}
	a.githubRunners = &githubrunner.Runners{Machine: machine, Log: a.Log, MemoryMB: func() int { return 0 }, DiskGB: func() int { return 0 },
		Configure: func(context.Context, string) (string, error) { return "works-once", nil }}
	machine.put(githubrunner.Found{ID: "rnr_1", Running: true})
	err := a.handleHostCommand(context.Background(), update(t, selfupdate.Arch(), sha(newBuild)))
	if !declined(err) || !strings.Contains(err.Error(), "a GitHub job is running") || program(t, a) != "the old build" || runs.updating {
		t.Fatalf("err = %v", err)
	}

	// Held by a ticket's run, then by a build that does not match: each gives the runners' hold back.
	_ = machine.Remove(context.Background(), "rnr_1")
	sandboxOf(t, runs, "formbricks-SY-1")
	start := command(t, map[string]any{"id": 8, "type": githubrunner.StartType, "runner_id": "rnr_2", "repository": "greet",
		"vm_limits": map[string]int{"place_max_mb": 4096, "work_room_mb": 9000}})
	for _, held := range []struct {
		state  sandbox.State
		digest string
	}{{sandbox.StateRunning, sha(newBuild)}, {sandbox.StateStopped, sha("another build")}} {
		driver.state = held.state
		if err := a.handleHostCommand(context.Background(), update(t, selfupdate.Arch(), held.digest)); !declined(err) {
			t.Fatalf("%v: err = %v", held.state, err)
		}
		if err := a.handleHostCommand(context.Background(), start); err != nil {
			t.Fatalf("after an update that did not happen, with the run %v: %v", held.state, err)
		}
		for deadline := time.Now().Add(30 * time.Second); ; time.Sleep(time.Millisecond) {
			if found, _ := machine.List(context.Background()); len(found) == 1 {
				break
			}
			if time.Now().After(deadline) {
				t.Fatal("the runner did not start")
			}
		}
		for deadline := time.Now().Add(30 * time.Second); ; time.Sleep(time.Millisecond) {
			_ = machine.Remove(context.Background(), "rnr_2")
			if a.githubRunners.HoldForUpdate(context.Background()) == nil {
				a.githubRunners.ReleaseUpdateHold()
				break
			}
			if time.Now().After(deadline) {
				t.Fatal("the runner's start did not end")
			}
		}
	}
	if limits := runs.limits.Load(); limits == nil || limits.WorkRoomMB != 9000 {
		t.Fatalf("limits %+v: the start's were not heard", limits)
	}
}
