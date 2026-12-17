package agent

import (
	"context"
	"slices"
	"sync"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// leaving is what goes from the host: what became of the removals at the last pass, and the manifest whose
// unnamed projects are stopping.
type leaving struct {
	mu       sync.Mutex
	removals []manifest.RemovalReport
	manifest manifest.Manifest
}

// keepManifest has every report that names m go by it: the slots it leaves for runs and what is stopping. It comes before
// the first of them: one that named m and went by the manifest before would say that a version m dropped is gone.
func (a *Agent) keepManifest(m manifest.Manifest) {
	a.reservedMemoryMB.Store(int64(m.ReservedMemoryMB))
	a.leaving.mu.Lock()
	defer a.leaving.mu.Unlock()
	a.leaving.manifest = m
}

// remove takes the environments m removes off the host and says at once what became of them: the rest of the pass may
// take long.
func (a *Agent) remove(ctx context.Context, m manifest.Manifest) {
	reports := a.applier.Remove(ctx, m)
	for _, report := range reports {
		if report.State == manifest.RemovalFailed {
			a.Log.Printf("environment %s could not be removed: %s", report.ID, report.Error)
		}
	}
	a.leaving.mu.Lock()
	a.leaving.removals = reports
	a.leaving.mu.Unlock()
	if len(reports) > 0 {
		a.askReport()
	}
}

// undo runs the undo of the deploys that serve, once nothing of what they replaced is left: neither a project m no
// longer names nor one started by hand that m takes away. Until then it waits for the next pass.
func (a *Agent) undo(ctx context.Context, m manifest.Manifest, adopted []manifest.AdoptedReport) {
	if !slices.ContainsFunc(m.Deploys, func(deploy manifest.Deploy) bool { return deploy.Undo != "" }) {
		return
	}
	for i, project := range m.Adopted {
		if project.Remove && (i >= len(adopted) || adopted[i].State != manifest.AdoptedRemoved) {
			return
		}
	}
	if unnamed, err := a.applier.Unnamed(m); err != nil || len(unnamed) > 0 {
		return
	}
	a.deployer.Undo(ctx, m.Deploys)
}

// leaveOutUndos takes the undos out of services: one that failed is the deploy's to say, and the site is not down for it.
func leaveOutUndos(m manifest.Manifest, services map[string]string) {
	for _, deploy := range m.Deploys {
		if deploy.Undo != "" {
			delete(services, deploy.Project.Name+"/"+deploy.Undo)
		}
	}
}

// putLeaving adds to report what became of the removals, and what is stopping when the report is of the manifest that
// says so.
func (a *Agent) putLeaving(report *manifest.Report) {
	report.CarriesUndo, report.CarriesRemovals = true, true
	a.leaving.mu.Lock()
	m := a.leaving.manifest
	report.Removals = a.leaving.removals
	a.leaving.mu.Unlock()
	if m.Deploys == nil || m.ID != report.HostManifestID {
		return
	}
	stopping, err := a.applier.Unnamed(m)
	if err != nil {
		a.Log.Printf("report: what is stopping: %v", err)
		return
	}
	report.Stopping = &stopping
}
