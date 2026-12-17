package agent

import (
	"context"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/usage"
)

// readsUsage says whether the host reads what its environments' services use: one that runs environments, on Linux.
func (a *Agent) readsUsage() bool { return a.Usage != nil && !a.EnvironmentsOff }

// watchUsage has the services of m read, those of a deploy on its way once it started.
func (a *Agent) watchUsage(m manifest.Manifest) {
	if a.readsUsage() {
		a.Usage.Watch(a.services(m))
	}
}

// putUsage adds to report what the services use, and answers what is to be called once Symphony took the report.
func (a *Agent) putUsage(report *manifest.Report) (accepted func()) {
	if !a.readsUsage() {
		return func() {}
	}
	var sent usage.Sent
	report.Usage, sent = a.Usage.Reported(time.Now())
	return func() { a.Usage.Accepted(sent, time.Now()) }
}

// readUsage starts the readings, and answers what waits for their end.
func (a *Agent) readUsage(ctx context.Context) (wait func()) {
	ended := make(chan struct{})
	go func() {
		defer close(ended)
		if a.readsUsage() {
			a.Usage.Run(ctx)
		}
	}()
	return func() { <-ended }
}
