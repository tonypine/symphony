package docker

import (
	"context"
	"path/filepath"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

// A sandbox's runner is started with `docker exec -d`, so nothing tells the agent it ended. A pass's runner
// is watched from its first session on: once its process is gone, the host ends the passes it never asked about.

// runnerAskedEvery is how often the process of a runner with UI sessions is looked for, and
// unclosedAgainEvery how often a pass the host ended is told again, unless the driver says otherwise.
const (
	runnerAskedEvery   = 5 * time.Second
	unclosedAgainEvery = uisession.UntoldAgainEvery
)

// every is a driver's own interval when it has one, else fallback.
func every(own, fallback time.Duration) time.Duration {
	if own > 0 {
		return own
	}
	return fallback
}

// unclosedPasses are the QA passes this host ended for a runner that is gone, for its reports.
func (d *Driver) unclosedPasses() *uisession.Unclosed {
	d.unclosedOnce.Do(func() {
		d.unclosed = &uisession.Unclosed{File: filepath.Join(d.StateRoot, "unclosed-passes.json"), Changed: d.tellChanged, Every: every(d.againEvery, unclosedAgainEvery), Log: d.Log}
		// The sessions an agent before this one served went with it.
		d.unclosed.AgentStarted(false)
	})
	return d.unclosed
}

// UnclosedPasses are the passes the host ended for a gone runner that are not closed or not checked.
func (d *Driver) UnclosedPasses() []manifest.UnclosedPass { return d.unclosedPasses().Passes() }

// UnclosedPassesReported is told a report reached Symphony.
func (d *Driver) UnclosedPassesReported() { d.unclosedPasses().Reported() }

// tellChanged asks the agent to report now; before its first run starts, the next heartbeat says it.
func (d *Driver) tellChanged() {
	d.agentMu.Lock()
	changed := d.passesChanged
	d.agentMu.Unlock()
	if changed != nil {
		changed()
	}
}

// watchRunner ends the passes of ticket's runner once it is gone: one watch a ticket, until then.
func (d *Driver) watchRunner(ticket string) {
	d.agentMu.Lock()
	server := d.agentServers[ticket]
	if server == nil || d.watched[server] {
		d.agentMu.Unlock()
		return
	}
	if d.watched == nil {
		d.watched = map[*uisession.Server]bool{}
	}
	d.watched[server] = true
	d.agentMu.Unlock()
	askedEvery := every(d.askedEvery, runnerAskedEvery)
	go func() {
		unasked := false
		for {
			time.Sleep(askedEvery)
			d.agentMu.Lock()
			served := d.agentServers[ticket] == server
			d.agentMu.Unlock()
			if !served {
				// The sandbox is removed, its sessions with it.
				break
			}
			runs, err := d.runnerRuns(context.Background(), ticket)
			if err != nil {
				if !unasked && d.Log != nil {
					d.Log.Printf("ui session: whether the runner of %s still runs is not known: %v", ticket, err)
				}
			} else if !runs {
				break
			}
			unasked = err != nil
		}
		d.agentMu.Lock()
		delete(d.watched, server)
		d.agentMu.Unlock()
		d.unclosedPasses().End(server, server.Untold())
	}()
}

// runnerRuns asks the sandbox's container whether the runner's process is there, by the control socket it was
// started with (StartRunner). A socket that refuses is no proof it is gone: one that is frozen, or busy, fills
// its backlog. An error says the container could not be asked.
func (d *Driver) runnerRuns(ctx context.Context, ticket string) (bool, error) {
	ctx, cancel := context.WithTimeout(ctx, controlTimeout)
	defer cancel()
	container, err := d.inspect(ctx, ticket)
	if err != nil {
		return false, err
	}
	if container == nil || container.State.Status != "running" {
		return false, nil
	}
	processes, err := run(ctx, nil, nil, "top", containerName(ticket), "-eo", "pid,args")
	if err != nil {
		return false, err
	}
	return strings.Contains(string(processes), " --control "+controlDir+"/"+controlSocket), nil
}
