package agent

import (
	"context"
	"encoding/json"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/githubrunner"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// A Mac's machine runs GitHub jobs in its job VMs: Symphony's github_runner.start reaches its runners, its reports say how
// they stand as a host's do, one Symphony took the end of is removed, and the job VM's settings come with the report's
// answer.
func TestAMachineRunsGitHubJobsAndReportsThemAsAHostDoes(t *testing.T) {
	fake := &symphony{jobVM: `{"cpu":4,"memory_mb":8192,"slots":2}`}
	a := machineAgent(t, fake, &fakeVM{exists: true, owner: madeForThisMachine, state: "Running", platform: "macos"})
	machine := &jobs{}
	a.GitHubJobs = machine
	ctx := context.Background()
	if err := a.Start(ctx); err != nil {
		t.Fatal(err)
	}
	if a.JobVMSettings() != nil {
		t.Fatal("settings before Symphony said any")
	}
	if err := a.HandleVM(ctx, command(t, map[string]any{"id": 41, "type": githubrunner.StartType, "runner_id": "rnr_1", "repository": "greet"})); err != nil {
		t.Fatal(err)
	}
	eventually(t, "the runner starts", func() bool {
		machine.mu.Lock()
		defer machine.mu.Unlock()
		return len(machine.started) == 1
	})
	if started := machine.started[0]; started.Configuration != "works-once" || started.Repository != "greet" {
		t.Fatalf("started %+v", started)
	}

	last := func() manifest.Report {
		fake.mu.Lock()
		defer fake.mu.Unlock()
		return fake.reports[len(fake.reports)-1]
	}
	a.MachinePass(ctx)
	report := last()
	if report.GitHubRunner == nil || !report.GitHubRunner.Ready || len(report.GitHubRunners) != 1 || report.GitHubRunners[0].State != manifest.GitHubRunnerRunning {
		t.Fatalf("report %+v %+v", report.GitHubRunner, report.GitHubRunners)
	}
	if got := a.JobVMSettings(); got == nil || *got != (channel.JobVMSettings{CPU: 4, MemoryMB: 8192, Slots: 2}) {
		t.Fatalf("job VM settings %+v", got)
	}

	// A running job holds the update; the hold given back lets runners start again.
	if err := a.holdMachineForUpdate(ctx, nil); !declined(err) || !strings.Contains(err.Error(), "a GitHub job is running") {
		t.Fatalf("err = %v", err)
	}

	machine.put(githubrunner.Found{ID: "rnr_1", Output: "the job is done"})
	a.MachinePass(ctx)
	if runners := last().GitHubRunners; len(runners) != 1 || runners[0].State != manifest.GitHubRunnerEnded || runners[0].Output != "the job is done" {
		t.Fatalf("report %+v", runners)
	}
	if found, _ := machine.List(ctx); len(found) != 0 {
		t.Fatalf("not removed once Symphony took its end: %+v", found)
	}
	// An answer that says nothing of the job VM leaves what the last said.
	fake.mu.Lock()
	fake.jobVM = ""
	fake.mu.Unlock()
	a.MachinePass(ctx)
	if runners := last().GitHubRunners; runners == nil || len(runners) != 0 {
		t.Fatalf("report %+v", runners)
	}
	if got := a.JobVMSettings(); got == nil || got.Slots != 2 {
		t.Fatalf("job VM settings %+v", got)
	}

	if err := a.holdMachineForUpdate(ctx, nil); err != nil {
		t.Fatal(err)
	}
	if err := a.HandleVM(ctx, command(t, map[string]any{"id": 42, "type": githubrunner.StartType, "runner_id": "rnr_2", "repository": "greet"})); err == nil {
		t.Fatal("a runner started while the update holds the machine")
	}
	a.releaseMachine()
	if err := a.HandleVM(ctx, command(t, map[string]any{"id": 43, "type": githubrunner.StopType, "runner_id": "rnr_2"})); err != nil {
		t.Fatal(err)
	}
}

func TestAMachineThatRunsNoGitHubJobsDeclinesOne(t *testing.T) {
	fake := &symphony{}
	a := machineAgent(t, fake, &fakeVM{})
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	err := a.HandleVM(context.Background(), command(t, map[string]any{"id": 7, "type": githubrunner.StartType, "runner_id": "rnr_1", "repository": "greet"}))
	if !declined(err) || !strings.Contains(err.Error(), "this machine runs no GitHub jobs") {
		t.Fatalf("err = %v", err)
	}
	a.MachinePass(context.Background())
	if report := fake.reports[len(fake.reports)-1]; report.GitHubRunner != nil {
		t.Fatalf("report %+v", report.GitHubRunner)
	}
}

// recoveringJobs are GitHub jobs that run atRecovery when the agent has them find what an earlier agent left.
type recoveringJobs struct {
	jobs
	atRecovery func()
}

func (r *recoveringJobs) Recover(context.Context) { r.atRecovery() }

// A machine has its GitHub jobs find what an earlier agent left before its first report.
func TestAMachineRecoversItsGitHubJobsBeforeItsFirstReport(t *testing.T) {
	fake := &symphony{}
	a := machineAgent(t, fake, &fakeVM{exists: true, owner: madeForThisMachine, state: "Running", platform: "macos"})
	reportsAtRecovery := make(chan int, 1)
	a.GitHubJobs = &recoveringJobs{atRecovery: func() {
		fake.mu.Lock()
		defer fake.mu.Unlock()
		reportsAtRecovery <- len(fake.reports)
	}}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- a.RunMachine(ctx) }()
	reports := <-reportsAtRecovery
	eventually(t, "a report", func() bool {
		fake.mu.Lock()
		defer fake.mu.Unlock()
		return len(fake.reports) > 0
	})
	cancel()
	<-done
	if reports != 0 {
		t.Fatalf("%d reports before the recovery", reports)
	}
}

// fencedJobs are GitHub jobs whose job VMs run behind a network fence that stands as fence says.
type fencedJobs struct {
	jobs
	fence manifest.JobVMFence
}

func (f *fencedJobs) Fence(context.Context) *manifest.JobVMFence { return &f.fence }

// A Mac's machine reports where its network fence stands, so the app knows what to offer; a machine whose GitHub jobs have
// no fence reports none.
func TestAMachineReportsWhereItsNetworkFenceStands(t *testing.T) {
	fake := &symphony{}
	a := machineAgent(t, fake, &fakeVM{exists: true, owner: madeForThisMachine, state: "Running", platform: "macos"})
	ready := manifest.JobVMFence{State: manifest.JobVMFenceReadyToInstall, Source: "/Users/someone/vms/softnet/0.26.0/softnet", Version: "0.26.0", SHA256: "abc"}
	a.GitHubJobs = &fencedJobs{fence: ready}
	ctx := context.Background()
	if err := a.Start(ctx); err != nil {
		t.Fatal(err)
	}
	a.MachinePass(ctx)
	fake.mu.Lock()
	report := fake.reports[len(fake.reports)-1]
	fake.mu.Unlock()
	if report.JobVMFence == nil || *report.JobVMFence != ready {
		t.Fatalf("fence %+v", report.JobVMFence)
	}
	sent, err := json.Marshal(report)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(sent), `"job_vm_fence":{"state":"ready_to_install","source":"/Users/someone/vms/softnet/0.26.0/softnet","version":"0.26.0","sha256":"abc"}`) {
		t.Fatalf("sent %s", sent)
	}

	plain := &symphony{}
	b := machineAgent(t, plain, &fakeVM{exists: true, owner: madeForThisMachine, state: "Running", platform: "macos"})
	b.GitHubJobs = &jobs{}
	if err := b.Start(ctx); err != nil {
		t.Fatal(err)
	}
	b.MachinePass(ctx)
	if fence := plain.reports[len(plain.reports)-1].JobVMFence; fence != nil {
		t.Fatalf("fence %+v", fence)
	}
}
