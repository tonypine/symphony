package agent

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/vmsession"
)

// ticketVMs are the sandboxes of a Mac's machine: a VM each, of which as many run as places says.
type ticketVMs struct {
	*sandboxes
	places int
	// ended is what the driver was given to tell a runner's end; recovering, when set, is told of each Recover.
	ended      func()
	recovering func()
}

func (v *ticketVMs) OpenSession(_ context.Context, box sandbox.Sandbox, opening vmsession.Opening) (vmsession.Carried, error) {
	return nil, errors.Join(v.record("session "+box.Key+" "+opening.Kind), errors.New("its shell is broken"))
}
func (v *ticketVMs) Places(context.Context) (int, error) { return v.places, nil }
func (v *ticketVMs) Capabilities() map[string]string     { return map[string]string{"xcode": "27.1"} }
func (v *ticketVMs) Recover(_ context.Context, ended func()) error {
	v.ended = ended
	if v.recovering != nil {
		v.recovering()
	}
	return v.record("recover")
}

// macAgent is a Mac's machine agent whose tickets' sandboxes are VMs.
func macAgent(t *testing.T, fake *symphony) (*Agent, *ticketVMs) {
	t.Helper()
	runs, driver, _, _ := newRuns(t, t.TempDir())
	a := machineAgent(t, fake, &fakeVM{exists: true, owner: madeForThisMachine, state: "Running", platform: "macos"})
	vms := &ticketVMs{sandboxes: driver, places: 2}
	a.Sandboxes, a.Runners, a.HostKind = vms, runs.Runners, "macos"
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	// The runners and secrets of the tests' runs.
	a.runs.DownloadRunner, a.runs.DownloadClaudeCode, a.runs.Secret = runs.DownloadRunner, runs.DownloadClaudeCode, runs.Secret
	a.runs.Restore(context.Background())
	return a, vms
}

func (s *symphony) lastReport() manifest.Report {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.reports[len(s.reports)-1]
}

func TestAMacTakesARunFromItsStartToItsEnd(t *testing.T) {
	fake := &symphony{}
	a, vms := macAgent(t, fake)
	ctx := context.Background()
	a.MachinePass(ctx)
	if capacity := fake.lastReport().Capacity; capacity == nil || capacity.HostKind != "macos" || capacity.SlotsTotal != 2 || capacity.SlotsUsed != 0 ||
		!capacity.PlacesByRuns || capacity.Capabilities["xcode"] != "27.1" || capacity.Platform != testPlatform {
		t.Fatalf("capacity %+v", capacity)
	}
	if err := a.HandleVM(ctx, start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	// The run's start is reported at once, not at the next interval.
	select {
	case <-a.wakeSignal():
	default:
		t.Fatal("no pass was asked for")
	}
	a.MachinePass(ctx)
	report := fake.lastReport()
	if len(report.Runs) != 1 || report.Runs[0].RunID != "run-1" || report.Runs[0].RunnerGone || report.Capacity.SlotsUsed != 1 || len(report.Capacity.Sandboxes) != 1 {
		t.Fatalf("runs %+v, capacity %+v", report.Runs, report.Capacity)
	}
	if !report.VMSessions {
		t.Fatal("offers no session in its runs' VMs")
	}
	if err := a.HandleVM(ctx, command(t, map[string]any{"id": 3, "type": "run.remove", "run_id": "run-1"})); err != nil {
		t.Fatal(err)
	}
	a.MachinePass(ctx)
	if report := fake.lastReport(); len(report.Runs) != 0 || len(report.Capacity.Sandboxes) != 0 || vms.count("remove ") != 1 {
		t.Fatalf("runs %+v, %v", report.Runs, vms.calls)
	}
}

// A Mac's tickets' runs wait until it holds the Claude Code Symphony pins: the answer to its report names it, as any
// host's does, and the Mac fetches it and reports it ready.
func TestAMacFetchesTheClaudeCodeItsReportsAnswerPins(t *testing.T) {
	fake := &symphony{answer: `{"host_id":"hst_mac","claude_code":{"version":"2.1.337","platform":"` + testPlatform + `","sha256":"` + claudeCodeDigest + `"},"job_vm_keep":[]}`}
	a, _ := macAgent(t, fake)
	a.claudeCode.Download = a.runs.DownloadClaudeCode
	ctx, cancel := context.WithCancel(context.Background())
	ended := make(chan struct{})
	go func() {
		defer close(ended)
		a.claudeCode.Run(ctx)
	}()
	defer func() { cancel(); <-ended }()
	a.MachinePass(ctx)
	deadline := time.After(10 * time.Second)
	for {
		select {
		case <-a.wakeSignal():
		case <-deadline:
			t.Fatalf("never ready: %+v", fake.lastReport().Capacity.ClaudeCode)
		}
		a.MachinePass(ctx)
		if status := fake.lastReport().Capacity.ClaudeCode; status != nil && *status == (manifest.ClaudeCodeStatus{Version: "2.1.337", State: manifest.ClaudeCodeReady}) {
			return
		}
	}
}

// The Mac's own shell and screen are no session of Symphony's: one opens in the VM of a run that is on it, or nowhere.
func TestAPersonsSessionOnAMacOpensInItsRunsVMOnly(t *testing.T) {
	sessions := sessionSymphony{ended: make(chan channel.SessionOutput, 1)}
	a, vms := macAgent(t, &symphony{})
	a.vmSessions.Symphony = sessions
	ctx := context.Background()
	if err := a.HandleVM(ctx, start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	open := func(run string) error {
		return a.HandleVM(ctx, command(t, map[string]any{"id": 4, "type": "session.open", "session_id": "s1", "kind": "shell", "cols": 80, "rows": 24, "run_id": run}))
	}
	if err := open(""); !declined(err) {
		t.Fatalf("a session of no run: %v", err)
	}
	for run, why := range map[string]string{"run-1": "its shell is broken", "run-9": "the run is not on this Mac"} {
		if err := open(run); err != nil {
			t.Fatal(err)
		}
		if end := <-sessions.ended; *end.Exit != vmsession.StatusLost || !strings.Contains(end.Cause, why) {
			t.Fatalf("%s ended with %q", run, end.Cause)
		}
	}
	if vms.count("session ") != 1 {
		t.Fatalf("%v", vms.calls)
	}
}

func TestARunHoldsTheMacsUpdateUntilItEnds(t *testing.T) {
	a, vms := macAgent(t, &symphony{})
	ctx := context.Background()
	if err := a.HandleVM(ctx, start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	vms.state = sandbox.StateRunning
	if err := a.holdMachineForUpdate(ctx, nil); !declined(err) || !strings.Contains(err.Error(), "a runner is running") {
		t.Fatalf("err = %v", err)
	}
	vms.state = sandbox.StateStopped
	if err := a.holdMachineForUpdate(ctx, nil); err != nil {
		t.Fatal(err)
	}
	if err := a.HandleVM(ctx, start(t, "run-2", runSpec)); err == nil {
		t.Fatal("a run started while the update holds the Mac")
	}
	if err := a.HandleVM(ctx, command(t, map[string]any{"id": 5, "type": "session.open", "session_id": "s2", "kind": "shell", "cols": 80, "rows": 24, "run_id": "run-1"})); err == nil {
		t.Fatal("a session opened while the update holds the Mac")
	}
	a.releaseMachine()
	// Held by a GitHub job instead: the runs are not left held.
	a.vms()[0].changing.Lock()
	if err := a.holdMachineForUpdate(ctx, nil); !declined(err) {
		t.Fatalf("err = %v", err)
	}
	a.vms()[0].changing.Unlock()
	if a.runs.updating {
		t.Fatal("the runs are held by an update that is not made")
	}
}

// A run whose VM the new agent did not take on yet would be reported gone, and Symphony would end it.
func TestAMacTakesOnTheRunsAnEarlierAgentLeftBeforeItsFirstReport(t *testing.T) {
	fake := &symphony{}
	a, vms := macAgent(t, fake)
	if err := a.HandleVM(context.Background(), start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	reports := make(chan int, 1)
	vms.recovering = func() {
		fake.mu.Lock()
		defer fake.mu.Unlock()
		reports <- len(fake.reports)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- a.RunMachine(ctx) }()
	select {
	case before := <-reports:
		if before != 0 {
			t.Fatalf("%d reports before", before)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the runs were not taken on")
	}
	eventually(t, "a report", func() bool {
		fake.mu.Lock()
		defer fake.mu.Unlock()
		return len(fake.reports) > 0
	})
	// No sandbox is made again for it: a VM with no run going stays off.
	if vms.count("create ") != 1 {
		t.Fatalf("calls %v", vms.calls)
	}
	cancel()
	<-done
}
