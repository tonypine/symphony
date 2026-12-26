package agent

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"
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

// A host's containers are told apart by what Symphony made them for: a going run's sandbox with its services, a GitHub job's
// runner; a site, and a sandbox kept with no run going, are nobody's. Docker is asked once for each new container.
func TestAHostsContainersAreItsRunsAndGitHubJobs(t *testing.T) {
	a, logs := setup(t, &symphony{}, &docker{})
	listings, listed := 0, "5b0c|web-issue-1|\ndb01|web-issue-1|\n9a01||rnr_1\n517e||\n4e97|web-issue-2|\n"
	var fails error
	a.Docker = func(_ context.Context, _ string, args ...string) ([]byte, error) {
		listings++
		if want := []string{"ps", "--all", "--no-trunc", "--format", containerOwnerFormat}; !slices.Equal(args, want) {
			t.Errorf("docker %q", args)
		}
		return []byte(listed), fails
	}
	a.runs = &Runs{going: map[string]string{"web-issue-1": "run-1"}}
	of := func(containers ...string) string {
		items, known := a.workItemsOf(context.Background(), containers)
		return fmt.Sprint(items, known)
	}
	all := []string{"4e97", "517e", "5b0c", "9a01", "buildkit", "db01"}
	want := "map[5b0c:{run-1 run} 9a01:{rnr_1 github_job} db01:{run-1 run}] true"
	if got := of(all...); got != want || of(all...) != want || listings != 1 {
		t.Fatalf("they are %s after %d listings", got, listings)
	}
	// Another run in a sandbox that was kept: the container is known, whose it is now is asked of the runs.
	a.runs.markGoing("web-issue-2", "run-2")
	if got := of("4e97"); got != "map[4e97:{run-2 run}] true" || listings != 1 {
		t.Fatalf("it is %s after %d listings", got, listings)
	}
	// A container Docker can't be asked of leaves nobody known, said once, until it answers.
	listed, fails = "no daemon", errors.New("exit status 1")
	if got := of("4e97", "9a02"); got != "map[] false" || of("4e97", "9a02") != got || strings.Count(logs.String(), "docker ps: exit status 1: no daemon") != 1 {
		t.Fatalf("they are %s, logged %s", got, logs)
	}
	listed, fails = "4e97|web-issue-2|\n9a02||rnr_2\n", nil
	if got := of("4e97", "9a02"); got != "map[4e97:{run-2 run} 9a02:{rnr_2 github_job}] true" {
		t.Fatalf("they are %s", got)
	}
	a.runs = nil
	if got := of("4e97"); got != "map[] true" {
		t.Fatalf("they are %s before the runs are read", got)
	}
}
