//go:build !windows

package macuser

import (
	"context"
	"net/http"
	"path/filepath"

	"github.com/tonypine/symphony/host_agent/internal/desktop"
)

// OneAccount is a ticket's VM as the desktop's parts see it (package vmuser): the desktop user owns the ticket's files and
// runs its runner, so nothing is handed over between two accounts, and no profile stands around a command: the VM is the
// wall.
type OneAccount struct {
	// Environment is what every command of the user's gets beside its own: the VM's way out and its roots.
	Environment []string
	// RunnerMark is the "NAME=value" the runner's environment carries, and so all it starts: a pass's end never takes them
	// for what the pass left (desktop.Sessions), though they run as the same user from the same home.
	RunnerMark string
	// FillRuntimes installs runtimes (tool -> version) in the VM.
	FillRuntimes func(ctx context.Context, runtimes map[string]string) error
}

// UseOneAccount has the driver serve the desktop of a ticket's VM. Only VMDesktopHandler is asked of it then.
func (d *Driver) UseOneAccount(account OneAccount) {
	d.oneAccount = &account
	all := d.DesktopProcesses
	d.DesktopProcesses = func(ctx context.Context) ([]desktop.Process, error) {
		processes, err := all(ctx)
		if err != nil {
			return nil, err
		}
		user, found, err := d.lookup(ctx, d.desktopUserName())
		if err != nil || !found {
			return nil, err
		}
		// One whose environment macOS hides may be the runner's: it is left.
		marked, hidden, err := d.markedProcesses(ctx, user, account.RunnerMark, nil)
		if err != nil {
			return nil, err
		}
		var left []desktop.Process
		for _, process := range processes {
			_, runners := marked[process.PID]
			_, unknown := hidden[process.PID]
			if !runners && !unknown {
				left = append(left, process)
			}
		}
		return left, nil
	}
}

// VMDesktopHandler is what the desktop socket of ticket's VM answers (desktopHandler).
func (d *Driver) VMDesktopHandler(ticket string) http.Handler {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.desktopHandler(ticket)
}

// owner is the user ticket's files are, and its runner runs as: its own, or in its VM the desktop user.
func (d *Driver) owner(ticket string) string {
	if d.oneAccount != nil {
		return d.desktopUserName()
	}
	return userName(ticket)
}

func (d *Driver) home(ticket string) string { return filepath.Join(d.HomeRoot, d.owner(ticket)) }
