package agent

import (
	"context"
	"fmt"
	"slices"
	"strings"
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
		a.VMUsage.Run(ctx, vmusage.Reader{Log: a.Log, WorkItemsOf: a.workItemsOf})
	}()
	return func() { <-ended }
}

// putVMUsage adds to report the minutes that are over and the diagnostics kept, and answers what is to be called once
// Symphony took the report.
func (a *Agent) putVMUsage(report *manifest.Report) (accepted func()) {
	if a.VMUsage == nil {
		return func() {}
	}
	sent := a.VMUsage.Report(report, a.VMUsage.Now())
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

// containerOwner is what a container of the host was made for, by its labels, which never change: the sandbox it is, or is an
// app service of (sandbox/docker), or the GitHub runner it is (githubrunner). Neither is another's, as a site's.
type containerOwner struct{ sandbox, runner string }

const containerOwnerFormat = `{{.ID}}|{{.Label "symphony.ticket"}}|{{.Label "symphony.github-runner"}}`

// containersListedWithin bounds the listing a reading of the processes waits for: less than the time between two.
const containersListedWithin = 3 * time.Second

// workItemsOf is vmusage.WorkItemsOf. Docker is asked only once a container it did not list before is read.
func (a *Agent) workItemsOf(ctx context.Context, containers []string) (map[string]manifest.WorkItem, bool) {
	if err := a.learnContainerOwners(ctx, containers); err != nil {
		if said := err.Error(); said != a.containersUnread && ctx.Err() == nil {
			a.containersUnread = said
			a.Log.Printf("vm usage: what each run and GitHub job uses is not read: %v", err)
		}
		return nil, false
	}
	a.containersUnread = ""
	var goingRuns map[string]string
	if a.runs != nil {
		goingRuns = a.runs.goingRuns()
	}
	items := map[string]manifest.WorkItem{}
	for _, container := range containers {
		owner := a.containerOwners[container]
		if run, isGoing := goingRuns[owner.sandbox]; isGoing {
			items[container] = manifest.WorkItem{ID: run, Kind: manifest.WorkItemRun}
		} else if owner.runner != "" {
			items[container] = manifest.WorkItem{ID: owner.runner, Kind: manifest.WorkItemGitHubJob}
		}
	}
	return items, true
}

// learnContainerOwners has containerOwners hold each of containers, and no other. One Docker does not list is nobody's.
func (a *Agent) learnContainerOwners(ctx context.Context, containers []string) error {
	owners := map[string]containerOwner{}
	isKnown := true
	for _, container := range containers {
		owner, known := a.containerOwners[container]
		owners[container], isKnown = owner, isKnown && known
	}
	if !isKnown {
		ctx, cancel := context.WithTimeout(ctx, containersListedWithin)
		defer cancel()
		output, err := a.Docker(ctx, "", "ps", "--all", "--no-trunc", "--format", containerOwnerFormat)
		if err != nil {
			return fmt.Errorf("docker ps: %w: %s", err, strings.TrimSpace(string(output)))
		}
		for _, line := range strings.Split(string(output), "\n") {
			fields := strings.Split(strings.TrimSpace(line), "|")
			if _, isRead := owners[fields[0]]; isRead && len(fields) == 3 {
				owners[fields[0]] = containerOwner{sandbox: fields[1], runner: fields[2]}
			}
		}
	}
	a.containerOwners = owners
	return nil
}
