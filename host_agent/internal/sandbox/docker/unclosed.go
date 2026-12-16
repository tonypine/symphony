package docker

import (
	"context"
	"path/filepath"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

// A sandbox's runner is started with `docker exec -d`, so nothing tells the agent it ended. A pass's runner
// is watched from its first session on: gone (it answers on its control socket no more), the host ends the
// passes it never asked about.

// runnerAskedEvery is how often a runner with UI sessions is looked for; runnerGoneAfter looks in a row
// without it, it is gone.
var runnerAskedEvery = 2 * time.Second

var unclosedAgainEvery = uisession.UntoldAgainEvery

const runnerGoneAfter = 3

// unclosedPasses are the QA passes this host ended for a runner that is gone, for its reports.
func (d *Driver) unclosedPasses() *uisession.Unclosed {
	d.unclosedOnce.Do(func() {
		d.unclosed = &uisession.Unclosed{File: filepath.Join(d.StateRoot, "unclosed-passes.json"), Changed: d.tellChanged, Every: unclosedAgainEvery, Log: d.Log}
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
	go func() {
		for missed := 0; missed < runnerGoneAfter; {
			time.Sleep(runnerAskedEvery)
			d.agentMu.Lock()
			served := d.agentServers[ticket] == server
			d.agentMu.Unlock()
			if !served {
				// The sandbox is removed, its sessions with it.
				break
			}
			if connection, err := d.dialControl(context.Background(), ticket); err == nil {
				connection.Close()
				missed = 0
			} else {
				missed++
			}
		}
		d.agentMu.Lock()
		delete(d.watched, server)
		d.agentMu.Unlock()
		d.unclosedPasses().End(server, server.Untold())
	}()
}
