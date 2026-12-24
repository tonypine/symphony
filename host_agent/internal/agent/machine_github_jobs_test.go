package agent

import (
	"context"
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"testing"
	"time"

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
	a.runs.Restore(ctx)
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

// keepingJobs are GitHub jobs told which job VMs Symphony keeps: each answer's list, nil for none said, and how many runners
// they held then.
type keepingJobs struct {
	jobs
	kept    [][]string
	runners []int
}

func (k *keepingJobs) Keep(repositories []string, _ time.Time) {
	found, _ := k.List(context.Background())
	k.kept, k.runners = append(k.kept, repositories), append(k.runners, len(found))
}

// Each answer tells the machine which job VMs Symphony keeps (job_vm_keep), before the runners whose end it took are removed:
// whether their VM stays is that answer's to say. A Symphony that says nothing of it is told as nil, and an empty list as
// one that keeps none.
func TestEachAnswerSaysWhichJobVMsToKeepBeforeTheEndedRunnersGo(t *testing.T) {
	fake := &symphony{answer: `{"job_vm_keep":["greet"]}`}
	a := machineAgent(t, fake, &fakeVM{exists: true, owner: madeForThisMachine, state: "Running", platform: "macos"})
	machine := &keepingJobs{}
	a.GitHubJobs = machine
	ctx := context.Background()
	if err := a.Start(ctx); err != nil {
		t.Fatal(err)
	}
	machine.put(githubrunner.Found{ID: "rnr_1", Output: "done"})
	a.MachinePass(ctx)
	a.MachinePass(ctx)
	for _, answer := range []string{`{"job_vm_keep":[]}`, `{}`} {
		fake.mu.Lock()
		fake.answer = answer
		fake.mu.Unlock()
		a.MachinePass(ctx)
	}
	if len(machine.kept) != 4 || !slices.Equal(machine.kept[0], []string{"greet"}) || machine.kept[2] == nil || len(machine.kept[2]) != 0 || machine.kept[3] != nil {
		t.Fatalf("kept %#v", machine.kept)
	}
	// The first answer took the ended runner's end: it was still there when the machine heard what to keep.
	if machine.runners[0] != 1 || machine.runners[1] != 0 {
		t.Fatalf("runners at each answer %v", machine.runners)
	}
}

// Symphony says which job VM a Mac keeps the moment it changes, on the stream: the Mac hears it then, at no report's time.
func TestAMacHearsWhichJobVMsToKeepOnItsStream(t *testing.T) {
	fake := &symphony{}
	a := machineAgent(t, fake, &fakeVM{exists: true, owner: madeForThisMachine, state: "Running", platform: "macos"})
	machine := &keepingJobs{}
	a.GitHubJobs = machine
	ctx := context.Background()
	if err := a.Start(ctx); err != nil {
		t.Fatal(err)
	}
	before := len(machine.kept)
	for _, said := range []map[string]any{
		{"id": 1, "type": "job_vm.keep", "repositories": []string{"greet"}},
		{"id": 2, "type": "job_vm.keep", "repositories": []string{}},
	} {
		if err := a.HandleVM(ctx, command(t, said)); err != nil {
			t.Fatal(err)
		}
	}
	kept := machine.kept[before:]
	if len(kept) != 2 || !slices.Equal(kept[0], []string{"greet"}) || kept[1] == nil || len(kept[1]) != 0 {
		t.Fatalf("kept %#v", kept)
	}
	// A machine that runs no GitHub jobs declines it.
	a.GitHubJobs = nil
	if err := a.HandleVM(ctx, command(t, map[string]any{"id": 3, "type": "job_vm.keep", "repositories": []string{}})); !declined(err) {
		t.Fatalf("err = %v", err)
	}
}

// distrustingJobs are a Mac's GitHub jobs, which are told of a runner whose job ran code that is not its repository's
// (jobvm.Machine.Distrust).
type distrustingJobs struct {
	jobs
	distrusted []string
}

func (d *distrustingJobs) Distrust(_ context.Context, id string) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.distrusted = append(d.distrusted, id)
	return nil
}

// Symphony's github_runner.stop that says "untrusted" reaches the Mac's job VMs through the machine's command stream:
// they are told of the runner, and it is removed. A stop that does not say it tells them nothing.
func TestAMachinesStopThatSaysUntrustedReachesItsJobVMs(t *testing.T) {
	fake := &symphony{}
	a := machineAgent(t, fake, &fakeVM{exists: true, owner: madeForThisMachine, state: "Running", platform: "macos"})
	machine := &distrustingJobs{}
	a.GitHubJobs = machine
	ctx := context.Background()
	if err := a.Start(ctx); err != nil {
		t.Fatal(err)
	}
	machine.put(githubrunner.Found{ID: "rnr_1", Running: true})
	machine.put(githubrunner.Found{ID: "rnr_2", Running: true})
	if err := a.HandleVM(ctx, command(t, map[string]any{"id": 51, "type": githubrunner.StopType, "runner_id": "rnr_1", "untrusted": true})); err != nil {
		t.Fatal(err)
	}
	if err := a.HandleVM(ctx, command(t, map[string]any{"id": 52, "type": githubrunner.StopType, "runner_id": "rnr_2"})); err != nil {
		t.Fatal(err)
	}
	machine.mu.Lock()
	distrusted := slices.Clone(machine.distrusted)
	machine.mu.Unlock()
	if !slices.Equal(distrusted, []string{"rnr_1"}) {
		t.Fatalf("told of %q", distrusted)
	}
	if found, _ := machine.List(ctx); len(found) != 0 {
		t.Fatalf("not removed: %+v", found)
	}
}

// resizedJobs are a Mac's GitHub jobs, which are told when Symphony says other settings of the job VM
// (jobvm.Machine.SettingsChanged): slots are what the agent's settings said each time they were told.
type resizedJobs struct {
	jobs
	settings func() *channel.JobVMSettings
	slots    []int
}

func (r *resizedJobs) SettingsChanged() {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.slots = append(r.slots, r.settings().Slots)
}

// The job VM's settings that come with a report's answer reach the Mac's job VMs the moment they are other than the
// last: a start that waits for a slot looks again then. They are kept before the job VMs are told, and an answer that
// says the same, or nothing, tells them nothing.
func TestAMacsJobVMsAreToldWhenSymphonySaysOtherSettings(t *testing.T) {
	fake := &symphony{jobVM: `{"cpu":4,"memory_mb":8192,"slots":1}`}
	a := machineAgent(t, fake, &fakeVM{exists: true, owner: madeForThisMachine, state: "Running", platform: "macos"})
	machine := &resizedJobs{settings: a.JobVMSettings}
	a.GitHubJobs = machine
	ctx := context.Background()
	if err := a.Start(ctx); err != nil {
		t.Fatal(err)
	}
	told := func() []int {
		machine.mu.Lock()
		defer machine.mu.Unlock()
		return slices.Clone(machine.slots)
	}
	for _, pass := range []struct {
		answer string
		told   []int
	}{
		{"", []int{1}},
		{"", []int{1}},
		{`{"cpu":4,"memory_mb":8192,"slots":2}`, []int{1, 2}},
		{"-", []int{1, 2}},
	} {
		fake.mu.Lock()
		switch pass.answer {
		case "":
		case "-":
			fake.jobVM = ""
		default:
			fake.jobVM = pass.answer
		}
		fake.mu.Unlock()
		a.MachinePass(ctx)
		if got := told(); !slices.Equal(got, pass.told) {
			t.Fatalf("after the answer %q, told with slots %v, not %v", pass.answer, got, pass.told)
		}
	}
}

// madeOnDemand are a Mac's job VMs that are listed and deleted (jobvm.Machine).
type madeOnDemand struct {
	jobs
	vms     []manifest.MacosVM
	fails   error
	deleted []string
}

func (m *madeOnDemand) MacosVMs(context.Context) ([]manifest.MacosVM, error) { return m.vms, m.fails }
func (m *madeOnDemand) MacosImage(context.Context) *manifest.MacosImage {
	return &manifest.MacosImage{Reference: "the image", Copy: manifest.MacosCopy{State: manifest.MacosCopyReady}}
}
func (m *madeOnDemand) Delete(repository, madeAt string) error {
	m.deleted = append(m.deleted, repository+" "+madeAt)
	return m.fails
}

// ticketVMsListed are tickets' VMs that are listed (ticketvm.Driver).
type ticketVMsListed struct {
	*ticketVMs
	vms []manifest.MacosVM
}

func (v ticketVMsListed) MacosVMs(context.Context) ([]manifest.MacosVM, error) { return v.vms, nil }

func TestAMacReportsTheVMsItMadeOnDemandAndWhatFrom(t *testing.T) {
	fake := &symphony{answer: `{"ticket_vm":{"cpu":3,"memory_mb":6144}}`}
	a, vms := macAgent(t, fake)
	a.MachinePass(context.Background())
	if report := fake.lastReport(); report.MacosVMs != nil || report.MacosImage != nil {
		t.Fatalf("a Mac that lists none: %+v %+v", report.MacosVMs, report.MacosImage)
	}
	if said := a.TicketVMSettings(); said == nil || said.CPU != 3 || said.MemoryMB != 6144 {
		t.Fatalf("the ticket VM's settings: %+v", said)
	}
	made := &madeOnDemand{vms: []manifest.MacosVM{{Name: "symphony-job-greet", Kind: manifest.MacosVMForJobs, Key: "greet", State: manifest.MacosVMOn}}}
	a.Sandboxes, a.GitHubJobs = ticketVMsListed{ticketVMs: vms}, made
	fake.answers(`[]`, "")
	a.MachinePass(context.Background())
	report := fake.lastReport()
	if report.MacosVMs == nil || !slices.Equal(*report.MacosVMs, made.vms) || report.MacosImage == nil || report.MacosImage.Copy.State != "ready" {
		t.Fatalf("%+v %+v", report.MacosVMs, report.MacosImage)
	}
	// An answer that says nothing of the ticket VM leaves what was said.
	if said := a.TicketVMSettings(); said == nil || said.CPU != 3 {
		t.Fatalf("the ticket VM's settings: %+v", said)
	}
	made.vms = nil
	a.MachinePass(context.Background())
	if report := fake.lastReport(); report.MacosVMs == nil || len(*report.MacosVMs) != 0 {
		t.Fatalf("with none left: %+v", report.MacosVMs)
	}
	// Some that can't be read are not said to be gone.
	made.fails = errors.New("tart list failed")
	a.MachinePass(context.Background())
	if report := fake.lastReport(); report.MacosVMs != nil {
		t.Fatalf("unread: %+v", report.MacosVMs)
	}
}

func TestAMacDeletesTheJobVMAPersonAskedTo(t *testing.T) {
	a, _ := macAgent(t, &symphony{})
	ask := map[string]any{"id": 61, "type": "job_vm.delete", "name": "symphony-job-greet", "repository": "greet", "made_at": "2026-12-24T02:49:10Z"}
	if err := a.HandleVM(context.Background(), command(t, ask)); !declined(err) {
		t.Fatalf("with no job VMs: %v", err)
	}
	made := &madeOnDemand{}
	a.GitHubJobs = made
	if err := a.HandleVM(context.Background(), command(t, ask)); err != nil || !slices.Equal(made.deleted, []string{"greet 2026-12-24T02:49:10Z"}) {
		t.Fatalf("%v, deleted %q", err, made.deleted)
	}
	made.fails = errors.New("A GitHub job runs in it, or is about to.")
	if err := a.HandleVM(context.Background(), command(t, ask)); !declined(err) || !strings.Contains(err.Error(), "A GitHub job runs in it") {
		t.Fatalf("%v", err)
	}
	ask["made_at"] = 7
	if err := a.HandleVM(context.Background(), command(t, ask)); err == nil || declined(err) {
		t.Fatalf("%v", err)
	}
}
