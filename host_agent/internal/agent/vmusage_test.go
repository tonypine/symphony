package agent

import (
	"context"
	"errors"
	"fmt"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/githubrunner"
	"github.com/tonypine/symphony/host_agent/internal/jobvm"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/ticketvm"
	"github.com/tonypine/symphony/host_agent/internal/vmusage"
)

// A Mac says what each VM it made used with whose work it was: the run in a ticket's VM, the GitHub job in the job VM. A
// minute, and the diagnostics of a VM that went, are in each report until Symphony took one.
func TestAMacsReportsSayWhatItsVMsUsedAndForWhom(t *testing.T) {
	fake := &symphony{}
	a, _ := macAgent(t, fake)
	machine := &jobs{}
	a.GitHubJobs = machine
	a.VMUsage = &vmusage.Recorder{WorkIDs: a.WorkIDs}
	ctx := context.Background()
	runs := a.runs
	if err := a.Start(ctx); err != nil {
		t.Fatal(err)
	}
	a.runs.DownloadRunner, a.runs.DownloadClaudeCode, a.runs.Secret = runs.DownloadRunner, runs.DownloadClaudeCode, runs.Secret
	a.runs.Restore(ctx)
	if err := a.HandleVM(ctx, start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	if err := a.HandleVM(ctx, command(t, map[string]any{"id": 41, "type": githubrunner.StartType, "runner_id": "rnr_1", "repository": "greet"})); err != nil {
		t.Fatal(err)
	}
	ticketVM := vmusage.VM{Name: ticketvm.NamePrefix + a.runs.SandboxesWithGoingRun()[0], Kind: manifest.MacosVMForTicket}
	jobVM := vmusage.VM{Name: jobvm.NamePrefix + "greet", Kind: manifest.MacosVMForJobs}
	another := vmusage.VM{Name: ticketvm.NamePrefix + "another", Kind: manifest.MacosVMForTicket}
	for vm, want := range map[vmusage.VM]string{ticketVM: "[run-1]", jobVM: "[rnr_1]", {}: "[rnr_1 run-1]", another: "[]"} {
		if got := fmt.Sprint(a.WorkIDs(vm)); got != want {
			t.Errorf("at work in %+v are %s, not %s", vm, got, want)
		}
	}
	cores := 2.0
	for _, vm := range []vmusage.VM{ticketVM, jobVM} {
		// A minute ago: a minute is reported once it is over.
		a.VMUsage.Take(vm, vmusage.Reading{Cores: 4, MemoryMB: 6144, Whole: &manifest.WholeReading{CPUCores: &cores}}, time.Now().Add(-time.Minute))
		a.VMUsage.End(vm)
	}
	if err := a.VMUsage.KeepDiagnostics(jobVM.Name, `[{"name":"mds_1.diag","text":"CPU limit"}]`); err != nil {
		t.Fatal(err)
	}

	refused, cancel := context.WithCancel(ctx)
	cancel()
	a.MachinePass(refused)
	a.MachinePass(ctx)
	report := fake.lastReport()
	if len(report.UsageMinutes) != 2 || report.UsageMinutes[0].VM != ticketVM.Name || fmt.Sprint(report.UsageMinutes[1].WorkIDs) != "[rnr_1]" || len(report.VMDiagnostics) != 1 || report.VMDiagnostics[0].VM != jobVM.Name {
		t.Fatalf("report %+v %+v", report.UsageMinutes, report.VMDiagnostics)
	}
	a.MachinePass(ctx)
	if report := fake.lastReport(); len(report.UsageMinutes) != 0 || len(report.VMDiagnostics) != 0 {
		t.Fatalf("said again: %+v %+v", report.UsageMinutes, report.VMDiagnostics)
	}
}

// A host reads itself while its agent runs, and says it in its own reports.
func TestAHostSaysWhatItUsed(t *testing.T) {
	fake := &symphony{manifest: `{"id":"hmf_1","projects":[]}`}
	a, _ := setup(t, fake, &docker{})
	// A clock a minute ahead: the minute a reading is in is over for it, as a report only takes one that is.
	a.VMUsage = &vmusage.Recorder{WorkIDs: a.WorkIDs, Clock: func() time.Time { return time.Now().Add(time.Minute) }}
	if ids := a.WorkIDs(vmusage.VM{}); len(ids) != 0 {
		t.Fatalf("at work before the start: %v", ids)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	ended := make(chan error, 1)
	go func() { ended <- a.Run(ctx) }()
	eventually(t, "a reading", func() bool {
		a.VMUsage.End(vmusage.VM{})
		var kept manifest.Report
		a.VMUsage.Report(&kept, a.VMUsage.Now())
		return len(kept.UsageMinutes) > 0
	})
	cancel()
	if err := <-ended; err != nil && !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
	a.Pass(context.Background())
	if minutes := last(fake).UsageMinutes; len(minutes) == 0 || minutes[0].VM != "" || minutes[0].MemoryMB == 0 || len(minutes[0].Whole) == 0 {
		t.Fatalf("report %+v", minutes)
	}
}
