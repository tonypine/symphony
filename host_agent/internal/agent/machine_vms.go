package agent

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"slices"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/hostvm"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// vmCommand is what a command for a VM carries: the VM's host and its name on the machine, the step it is, Symphony's
// reason, and the settings to give it: flat with vm.reconfigure, as size with vm.create, whose address is the VM's where
// the machine gives fixed ones.
type vmCommand struct {
	HostID  string            `json:"host_id"`
	Name    string            `json:"name"`
	Reason  string            `json:"reason"`
	StepID  string            `json:"step_id"`
	Address string            `json:"address"`
	Size    *channel.Settings `json:"size"`
	channel.Settings
	// isNamed: the command is one of named_vm.*, for the VM it names and no other.
	isNamed bool
}

// firstVM is the machine's first VM (Agent.VM), made or not.
func (a *Agent) firstVM() *machineVM {
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	first := &a.machine.first
	if first.agent == nil {
		first.agent, first.name, first.driver = a, hostvm.FirstName, a.VM
	}
	return first
}

// vms are the machine's VMs, the first one first unless a person deleted it.
func (a *Agent) vms() []*machineVM {
	vms := []*machineVM{}
	if !a.isVMGone(hostvm.FirstName) {
		vms = append(vms, a.firstVM())
	}
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	return append(vms, a.machine.others...)
}

// openKnownVMs opens the VMs the machine holds beside the first, as their folders say: they are kept, reported and
// started with the agent whether or not Symphony answers.
func (a *Agent) openKnownVMs() {
	if a.Fleet == nil {
		return
	}
	names, err := a.Fleet.List()
	if err != nil {
		a.Log.Print(err)
		a.Board.Record(err.Error(), "")
		return
	}
	for _, name := range names {
		if a.isVMGone(name) {
			continue
		}
		if _, err := a.openVM(name, "", ""); err != nil {
			a.Log.Print(err)
			a.Board.Record(err.Error(), "")
		}
	}
}

// openAnsweredVMs opens the VMs Symphony says the machine has and this agent does not know yet. Each is prepared at the
// next pass. One a person deletes, or deleted, is not among them.
func (a *Agent) openAnsweredVMs(answer channel.ReportAnswer) {
	a.machine.mu.Lock()
	// One Symphony no longer asks for is no making that failed.
	maps.DeleteFunc(a.machine.unopened, func(name string, _ unopenedVM) bool { return answeredVM(answer, name) == nil })
	a.machine.mu.Unlock()
	for _, vm := range answer.HostVMs {
		if vm.Name == hostvm.FirstName || vm.Deleting || a.knownVM(vm.Name) != nil || errors.Is(a.readmitName(vm.Name, vm.HostID), errDeletedVM) {
			continue
		}
		opened, err := a.openVM(vm.Name, vm.Address, vm.HostID)
		a.machine.mu.Lock()
		if err != nil && !errors.Is(err, errUpdating) {
			if a.machine.unopened == nil {
				a.machine.unopened = map[string]unopenedVM{}
			}
			a.machine.unopened[vm.Name] = unopenedVM{hostID: vm.HostID, why: err.Error()}
		} else {
			delete(a.machine.unopened, vm.Name)
		}
		a.machine.mu.Unlock()
		if err != nil {
			a.Log.Print(err)
			continue
		}
		opened.keepSettings(vm.VMSettings)
	}
}

// unopenedVM is a VM Symphony asked for that could not be opened: its host, and why.
type unopenedVM struct{ hostID, why string }

// unopenedVMs are what a report says of the VMs that could not be opened: missing, their making failed with why.
func (a *Agent) unopenedVMs() []manifest.HostVM {
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	reported := []manifest.HostVM{}
	for _, name := range slices.Sorted(maps.Keys(a.machine.unopened)) {
		unopened := a.machine.unopened[name]
		failed := &manifest.HostVMCommand{Type: "vm.create", Error: unopened.why}
		reported = append(reported, manifest.HostVM{HostID: unopened.hostID, Name: name, State: "Missing", LastCommand: failed})
	}
	return reported
}

func (a *Agent) knownVM(name string) *machineVM {
	for _, vm := range a.vms() {
		if vm.name == name {
			return vm
		}
	}
	return nil
}

// errUpdating refuses a new VM while the agent is about to be replaced: the next one opens it.
var errUpdating = errors.New("the agent is being updated")

// openVM keeps the VM called name from now on, for host hostID; one already kept is answered as it is.
func (a *Agent) openVM(name, address, hostID string) (*machineVM, error) {
	if known := a.knownVM(name); known != nil {
		return known, nil
	}
	if a.Fleet == nil {
		return nil, fmt.Errorf("this machine holds no host VM beside %s", hostvm.FirstName)
	}
	driver, err := a.Fleet.Open(name, address)
	if err != nil {
		return nil, err
	}
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	if a.machine.updating {
		return nil, errUpdating
	}
	for _, vm := range a.machine.others {
		if vm.name == name {
			return vm, nil
		}
	}
	opened := &machineVM{agent: a, name: name, driver: driver, hostID: hostID}
	a.machine.others = append(a.machine.others, opened)
	return opened, nil
}

// vmOf is the VM a command is for: the one made for its host, else the one it names, unless that one is another host's.
// A command that names none, from a Symphony that knows one VM for each machine, is for the machine's only one, and for
// none when there are several. vm.create opens the VM it names, with its settings.
func (a *Agent) vmOf(ctx context.Context, step string, body vmCommand) (*machineVM, error) {
	if step == "vm.create" {
		return a.vmToCreate(body)
	}
	vms := a.vms()
	if len(vms) > 1 {
		a.learnHosts(ctx, vms)
	}
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	if body.HostID != "" {
		for _, vm := range vms {
			if vm.hostID == body.HostID {
				return vm, nil
			}
		}
	}
	for _, vm := range vms {
		if body.Name != vm.name {
			continue
		}
		// Symphony names the machine's own host for a VM it has no host of yet.
		if vm.owned && body.HostID != "" && body.HostID != a.hostID {
			return nil, fmt.Errorf("the host VM %s on this machine is host %s's, not %s's", vm.name, vm.hostID, body.HostID)
		}
		if !vm.owned && body.HostID != "" && body.HostID != a.hostID {
			vm.hostID = body.HostID
		}
		return vm, nil
	}
	if body.Name == "" && !body.isNamed && len(vms) == 1 && vms[0].isFirst() {
		return vms[0], nil
	}
	return nil, fmt.Errorf("this machine has no host VM %s (host %s)", body.Name, body.HostID)
}

func (a *Agent) vmToCreate(body vmCommand) (*machineVM, error) {
	if body.Size == nil {
		return nil, errors.New("vm.create carries no size")
	}
	if err := a.readmitName(body.Name, body.HostID); err != nil {
		return nil, err
	}
	vm, err := a.openVM(body.Name, body.Address, body.HostID)
	if err != nil {
		return nil, err
	}
	a.machine.mu.Lock()
	another := vm.owned && vm.hostID != body.HostID
	a.machine.mu.Unlock()
	if another {
		return nil, fmt.Errorf("the host VM %s on this machine is host %s's, not %s's", vm.name, vm.hostID, body.HostID)
	}
	vm.keepSettings(&channel.VMSettings{Current: body.Size})
	return vm, nil
}

// learnHosts asks the hypervisor whose each VM is that this agent has not looked at yet: a command may come before the
// first pass.
func (a *Agent) learnHosts(ctx context.Context, vms []*machineVM) {
	for _, vm := range vms {
		a.machine.mu.Lock()
		owned := vm.owned
		a.machine.mu.Unlock()
		if owned {
			continue
		}
		asked, cancel := context.WithTimeout(ctx, a.answerWithin())
		state, err := vm.driver.Inspect(asked)
		cancel()
		if err == nil && state.Exists {
			vm.sawOwner(state)
		}
	}
}

// holdMachineForUpdate takes every VM's change lock for the update, declined while a change of one (a restart, a
// recreate, its settings) is going or a GitHub job runs or starts in a job VM; they stay held until the agent exits, and
// no VM is opened and no runner started meanwhile.
func (a *Agent) holdMachineForUpdate(ctx context.Context, waiting []string) error {
	if err := a.runs.HoldForUpdate(ctx, waiting); err != nil {
		return err
	}
	if a.githubRunners != nil {
		if err := a.githubRunners.HoldForUpdate(ctx); err != nil {
			a.runs.ReleaseUpdateHold()
			return err
		}
	}
	a.machine.mu.Lock()
	a.machine.updating = true
	a.machine.mu.Unlock()
	for _, vm := range a.vms() {
		if !vm.changing.TryLock() {
			a.releaseMachine()
			return commands.Decline(vm.label("a change of the host VM is going"))
		}
		a.machine.held = append(a.machine.held, vm)
	}
	return a.vmSessions.HoldForUpdate()
}

// releaseMachine gives back what holdMachineForUpdate took.
func (a *Agent) releaseMachine() {
	for _, vm := range a.machine.held {
		vm.changing.Unlock()
	}
	a.machine.held = nil
	a.machine.mu.Lock()
	a.machine.updating = false
	a.machine.mu.Unlock()
	if a.githubRunners != nil {
		a.githubRunners.ReleaseUpdateHold()
	}
	a.runs.ReleaseUpdateHold()
	a.vmSessions.ReleaseUpdateHold()
}
