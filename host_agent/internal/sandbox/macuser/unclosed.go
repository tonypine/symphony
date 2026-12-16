//go:build !windows

package macuser

import (
	"slices"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

// unclosedAgainEvery is how often a pass whose app still runs, its runner gone, is looked at again.
var unclosedAgainEvery = 10 * time.Second

// unclosedPass is a pass the host ended for a runner that is gone, with what the next report says of it.
type unclosedPass struct {
	manifest.UnclosedPass
	reported bool
}

// endPassesOfGoneRunner ends the QA passes ticket's runner, now gone (a run cancelled, a runner that
// died), never asked the host about, and keeps what is not closed or not checked for the host's reports
// (UnclosedPasses), a report asked for each time that changes.
func (d *Driver) endPassesOfGoneRunner(sessions *uisession.Server) {
	if sessions == nil {
		return
	}
	sessions.EndUntold(unclosedAgainEvery, func(end uisession.UntoldEnd) {
		d.unclosedMu.Lock()
		at := slices.IndexFunc(d.unclosed, func(pass unclosedPass) bool { return pass.PassID == end.Pass })
		known := at >= 0
		switch {
		case end.Left != nil || end.Unchecked != "":
			pass := unclosedPass{UnclosedPass: manifest.UnclosedPass{PassID: end.Pass, StillRunning: end.Left != nil, Detail: end.Unchecked}}
			if end.Left != nil {
				pass.Detail = end.Left.Error()
			}
			if known {
				d.unclosed[at] = pass
			} else {
				d.unclosed = append(d.unclosed, pass)
			}
		case known:
			d.unclosed = slices.Delete(d.unclosed, at, at+1)
		}
		told := known || end.Left != nil || end.Unchecked != ""
		d.unclosedMu.Unlock()
		if told {
			d.tellChanged()
		}
	})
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
func (d *Driver) UnclosedPasses() []manifest.UnclosedPass {
	d.unclosedMu.Lock()
	defer d.unclosedMu.Unlock()
	var passes []manifest.UnclosedPass
	running := false
	for at := range d.unclosed {
		d.unclosed[at].reported = true
		running = running || d.unclosed[at].StillRunning
		passes = append(passes, d.unclosed[at].UnclosedPass)
	}
	if held := d.Desktop.Lock.BlockedBy(); held != nil && !running {
		passes = append(passes, manifest.UnclosedPass{StillRunning: true, Detail: held.Error()})
	}
	return passes
}

// UnclosedPassesReported is told a report reached Symphony: a pass no one could check, which it carried,
// is said once.
func (d *Driver) UnclosedPassesReported() {
	d.unclosedMu.Lock()
	defer d.unclosedMu.Unlock()
	d.unclosed = slices.DeleteFunc(d.unclosed, func(pass unclosedPass) bool { return pass.reported && !pass.StillRunning })
}
