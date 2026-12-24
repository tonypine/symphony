package jobvm

import (
	"context"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/vmusage"
)

// diagnosticsWithin is how long the deletion of a job VM waits for the diagnostics macOS wrote in it.
const diagnosticsWithin = 10 * time.Second

func usedVM(name string) vmusage.VM { return vmusage.VM{Name: name, Kind: manifest.MacosVMForJobs} }

// followUsage has what job VM name uses read from now on, by this agent's program, which the job copy has.
func (m *Machine) followUsage(name string) {
	if m.Usage != nil {
		m.Usage.Follow(usedVM(name), m.Tart, "exec", name, "/usr/bin/sudo", "-n", agentProgram, vmusage.ReadCommand)
	}
}

// leaveUsage ends the reading of job VM name, which goes.
func (m *Machine) leaveUsage(name string) {
	if m.Usage != nil {
		m.Usage.Leave(usedVM(name))
	}
}

// keepDiagnostics keeps, for the next report, what macOS wrote in job VM name of the programs that passed a limit: it goes
// with the VM. One that does not answer in time is deleted without.
func (m *Machine) keepDiagnostics(ctx context.Context, name string) {
	if m.Usage == nil {
		return
	}
	ctx, cancel := context.WithTimeout(ctx, diagnosticsWithin)
	defer cancel()
	printed, err := m.inGuest(ctx, name, "/usr/bin/sudo", "-n", agentProgram, vmusage.DiagnosticsCommand)
	if err == nil {
		err = m.Usage.Recorder.KeepDiagnostics(name, printed)
	}
	if err != nil {
		m.logf("the diagnostics of the job VM %s could not be read before it was deleted: %v", name, err)
	}
}
