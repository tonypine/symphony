package agent

import (
	"context"
	"slices"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/ticketvm"
	"github.com/tonypine/symphony/host_agent/internal/vmusage"
)

// recordVMUsage starts the readings of this host or machine, and answers what waits for their end.
func (a *Agent) recordVMUsage(ctx context.Context) (wait func()) {
	if a.VMUsage == nil {
		return func() {}
	}
	ended := make(chan struct{})
	go func() {
		defer close(ended)
		a.VMUsage.Run(ctx, vmusage.Reader{Log: a.Log})
	}()
	return func() { <-ended }
}

// putVMUsage adds to report the minutes that are over and the diagnostics kept, and answers what is to be called once
// Symphony took the report.
func (a *Agent) putVMUsage(report *manifest.Report) (accepted func()) {
	if a.VMUsage == nil {
		return func() {}
	}
	sent := a.VMUsage.Report(report, time.Now())
	return func() { a.VMUsage.Accepted(sent) }
}

// WorkIDs are the runs and the GitHub runners at work in vm, or on this host or machine for the zero VM. No runner is
// asked: it is what the last report found, with those that started and stopped since. A Mac has one job VM, so its GitHub
// runners are all in it.
func (a *Agent) WorkIDs(vm vmusage.VM) []string {
	ids := []string{}
	if a.runs != nil && vm.Kind != manifest.MacosVMForJobs {
		for sandbox, run := range a.runs.goingRuns() {
			if vm.Name == "" || vm.Name == ticketvm.NamePrefix+sandbox {
				ids = append(ids, run)
			}
		}
	}
	if a.githubRunners != nil && vm.Kind != manifest.MacosVMForTicket {
		ids = append(ids, a.githubRunners.AtWork()...)
	}
	slices.Sort(ids)
	return ids
}
