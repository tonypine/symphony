//go:build !windows

package macuser

import (
	"path/filepath"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

var unclosedAgainEvery = uisession.UntoldAgainEvery

// unclosedPasses are the QA passes this host ended for a runner that is gone, for its reports.
func (d *Driver) unclosedPasses() *uisession.Unclosed {
	d.unclosedMu.Lock()
	defer d.unclosedMu.Unlock()
	if d.unclosed == nil {
		d.unclosed = &uisession.Unclosed{
			File:         filepath.Join(filepath.Dir(d.StateRoot), "unclosed-passes.json"),
			HoldsDesktop: d.Desktop.Lock.BlockedBy,
			Changed:      d.tellChanged,
			Every:        unclosedAgainEvery,
			Log:          d.Log,
		}
	}
	return d.unclosed
}

// tellChanged asks the agent to report now; before its first run starts, the next heartbeat says it.
func (d *Driver) tellChanged() {
	d.mu.Lock()
	changed := d.passesChanged
	d.mu.Unlock()
	if changed != nil {
		changed()
	}
}

// UnclosedPasses are the passes the host ended for a gone runner that are not closed or not checked, and
// what holds the desktop now when no such pass says it.
func (d *Driver) UnclosedPasses() []manifest.UnclosedPass { return d.unclosedPasses().Passes() }

// UnclosedPassesReported is told a report reached Symphony.
func (d *Driver) UnclosedPassesReported() { d.unclosedPasses().Reported() }
