package installui

import (
	"errors"
	"fmt"
	"path/filepath"

	"github.com/tonypine/symphony/host_agent/internal/hyperv"
	"github.com/tonypine/symphony/host_agent/internal/installer"
)

// The steps of an uninstall, as the window shows them.
const (
	UninstallStepAgent = "agent"
	UninstallStepVM    = "vm"
	UninstallStepFiles = "files"
)

// The kinds of Removal.
const (
	// ActStopService stops and deletes the Windows service Target.
	ActStopService = "stop-service"
	// ActStopProcesses ends every process of the program named Target (the tray icon).
	ActStopProcesses = "stop-processes"
	// ActDeleteRunValue deletes the value Target of HKLM's Run key (the tray icon at login).
	ActDeleteRunValue = "delete-run-value"
	// ActRemoveVM removes the Hyper-V VM Target, its switch and its NAT (hyperv's names).
	ActRemoveVM = "remove-vm"
	// ActRemove removes the file or folder Target; Keep names an entry of the folder left there.
	ActRemove = "remove"
	// ActDeleteEntry deletes the Add/Remove Programs entry (UninstallKey).
	ActDeleteEntry = "delete-entry"
)

// Removal is one thing an uninstall does, in the step Step.
type Removal struct {
	Step   string
	Kind   string
	Target string
	Keep   string
}

// Paths is where the agent is on this machine.
type Paths struct {
	// Program is the agent's folder (C:\Program Files\Symphony).
	Program string
	// Data is Symphony's data folder (C:\ProgramData\Symphony): the agent's address, its identity,
	// its log and, under agent\vm, the host VM.
	Data string
	// Shortcut is the Start menu's "Symphony agent".
	Shortcut string
}

// The agent's names, as the install script makes them.
const (
	ServiceName  = "symphony-agent"
	AgentProgram = "symphony-agent.exe"
	RunValue     = "Symphony agent"
)

// errVMFound: the person was shown no host VM, so nothing said what removing this one deletes.
var errVMFound = errors.New("there is a host VM on this machine after all: press Erase to remove it too, or untick it")

// refuseRemoval is why the uninstall does nothing: the person was shown no host VM, and there is one, or
// Hyper-V does not say. It is asked by the elevated uninstall, which Hyper-V answers, before anything goes.
func refuseRemoval(vm VMRemoval, there func() (bool, error)) error {
	if vm != RemoveNoVM {
		return nil
	}
	found, err := there()
	if err != nil {
		return fmt.Errorf("whether there is a host VM could not be read, so nothing was removed: %w", err)
	}
	if found {
		return errVMFound
	}
	return nil
}

// Plan is what an uninstall does: it stops the agent (its service, its tray icon and any install
// window opened from the Start menu), removes its files, its Start menu shortcut and its
// Add/Remove Programs entry. The host VM, its disks and its network stay unless withVM: a person
// who kept it can still start it from Hyper-V.
func Plan(paths Paths, withVM bool) []Removal {
	actions := []Removal{
		{Step: UninstallStepAgent, Kind: ActStopService, Target: ServiceName},
		{Step: UninstallStepAgent, Kind: ActStopProcesses, Target: AgentProgram},
		// A window opened from the Start menu holds the agent's folder; the uninstall runs from a copy.
		{Step: UninstallStepAgent, Kind: ActStopProcesses, Target: installer.SetupProgram},
		{Step: UninstallStepAgent, Kind: ActDeleteRunValue, Target: RunValue},
	}
	if withVM {
		actions = append(actions, Removal{Step: UninstallStepVM, Kind: ActRemoveVM, Target: hyperv.New("", nil).Name})
	}
	actions = append(actions,
		Removal{Step: UninstallStepFiles, Kind: ActRemove, Target: paths.Program},
		Removal{Step: UninstallStepFiles, Kind: ActRemove, Target: paths.Shortcut},
	)
	if withVM {
		actions = append(actions, Removal{Step: UninstallStepFiles, Kind: ActRemove, Target: paths.Data})
	} else {
		agent := filepath.Join(paths.Data, "agent")
		actions = append(actions,
			Removal{Step: UninstallStepFiles, Kind: ActRemove, Target: agent, Keep: "vm"},
			Removal{Step: UninstallStepFiles, Kind: ActRemove, Target: filepath.Join(paths.Data, "logs")},
		)
	}
	return append(actions, Removal{Step: UninstallStepFiles, Kind: ActDeleteEntry, Target: UninstallKey})
}

// UninstallSteps is the uninstall window's steps from the events the elevated uninstall sent: the
// step it started last is running (failed, with why, when it failed) and those before it are done.
func UninstallSteps(withVM bool, events []Event) []Step {
	steps := []Step{{ID: UninstallStepAgent, Title: "Agent stopped"}}
	if withVM {
		steps = append(steps, Step{ID: UninstallStepVM, Title: "Host VM removed"})
	}
	steps = append(steps, Step{ID: UninstallStepFiles, Title: "Files removed"})
	current := -1
	for _, event := range events {
		switch event.Kind {
		case EventStep:
			for i := range steps {
				if steps[i].ID == event.Text {
					for j := 0; j < i; j++ {
						steps[j].State = Done
					}
					steps[i].State, current = Running, i
				}
			}
		case EventFailed:
			if current < 0 {
				current = 0
			}
			steps[current].State, steps[current].Detail = Failed, event.Text
		case EventDone:
			for i := range steps {
				steps[i].State = Done
			}
		}
	}
	return steps
}
