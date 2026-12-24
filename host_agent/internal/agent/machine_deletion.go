package agent

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/hostvm"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/state"
)

// A person deletes a host VM for good from Symphony (vm.delete). The machine keeps that on its disk (state.DeletedVMs)
// before it takes the command, and from then on nothing here prepares, starts or makes the VM: not the agent's start, not a
// report's answer, not a new pairing. A deletion cut short is carried on at the agent's next start. What is kept of a VM
// beside the first goes once Symphony names the VM no more, since only Symphony's word makes one; the first one's stays,
// since the agent makes a first VM where it finds none.

const commandVMDelete = "vm.delete"

// deletedVMState is the State reported of a VM that was deleted for good, while Symphony still names it.
const deletedVMState = "Deleted"

// errDeletedVM refuses what would make, start or change a VM a person deleted.
var errDeletedVM = errors.New("the host VM was deleted from Symphony: it is neither made nor changed again")

// deletedVMs is what the machine keeps of the host VMs a person deleted.
func (a *Agent) deletedVMs() *state.DeletedVMs {
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	if a.machine.deleted.Dir == "" {
		a.machine.deleted.Dir = a.StateDir
	}
	return &a.machine.deleted
}

// isVMGone is whether the VM called name was deleted for good, with all of its files.
func (a *Agent) isVMGone(name string) bool {
	kept, _, err := a.deletedVMs().Find(name)
	return err == nil && kept.Gone
}

// refuseDeleted is errDeletedVM for a VM a person deleted, or asked to, and why that could not be read.
func (v *machineVM) refuseDeleted() error {
	_, deleted, err := v.agent.deletedVMs().Find(v.name)
	if err != nil {
		return err
	}
	if deleted {
		return errDeletedVM
	}
	return nil
}

// isDeleted is whether a person deleted the VM, or asked to.
func (v *machineVM) isDeleted() bool { return errors.Is(v.refuseDeleted(), errDeletedVM) }

// readmitName has the name of a deleted VM free again for host hostID, a VM a person added since; errDeletedVM when hostID
// is the deleted one's. The first VM's never is: nobody adds one of its name.
func (a *Agent) readmitName(name, hostID string) error {
	kept, deleted, err := a.deletedVMs().Find(name)
	switch {
	case err != nil:
		return err
	case !deleted:
		return nil
	case name != hostvm.FirstName && kept.Gone && hostID != "" && hostID != kept.HostID:
		return a.deletedVMs().Forget(name)
	}
	return errDeletedVM
}

// takeDeletion takes a vm.delete: it is kept before the command is acked, ends what the agent is doing to the VM, and is
// carried out beside the passes. One for a VM that is gone is done already.
func (a *Agent) takeDeletion(ctx context.Context, body vmCommand) error {
	if body.Name == "" {
		return commands.Decline("vm.delete names no host VM")
	}
	asked := state.DeletedVM{HostID: body.HostID, StepID: body.StepID}
	var vm *machineVM
	if !a.isVMGone(body.Name) {
		found, err := a.vmToDelete(ctx, body)
		if err != nil {
			return commands.Decline(err.Error())
		}
		vm = found
	}
	asked.Gone = vm == nil
	if err := a.deletedVMs().Keep(body.Name, asked); err != nil {
		return commands.Decline(err.Error())
	}
	a.machine.mu.Lock()
	delete(a.machine.unopened, body.Name)
	a.machine.mu.Unlock()
	if vm == nil {
		a.WakeUp()
		return nil
	}
	vm.record("Symphony asked: "+commandVMDelete, body.Reason)
	vm.interrupt()
	vm.deleteBeside(ctx, body.Reason)
	return nil
}

// vmToDelete is the VM a vm.delete is for; nil when the machine holds nothing of one.
func (a *Agent) vmToDelete(ctx context.Context, body vmCommand) (*machineVM, error) {
	if a.knownVM(body.Name) != nil {
		return a.vmOf(ctx, commandVMDelete, body)
	}
	if a.Fleet == nil {
		return nil, nil
	}
	names, err := a.Fleet.List()
	if err != nil || !slices.Contains(names, body.Name) {
		return nil, err
	}
	return a.openVM(body.Name, body.Address, body.HostID)
}

// resumeDeletion carries on, at the agent's start, a deletion of the VM an earlier agent took and did not end.
func (v *machineVM) resumeDeletion(ctx context.Context) {
	v.deleteBeside(ctx, "It was asked before the agent started.")
}

// deleteBeside deletes the VM beside the passes, after the commands that came before, and wakes them once it ended.
func (v *machineVM) deleteBeside(ctx context.Context, reason string) {
	a := v.agent
	before, done := v.takeTurn()
	v.countDeletions(1)
	a.machine.work.Add(1)
	go func() {
		defer a.machine.work.Done()
		defer a.WakeUp()
		if before != nil {
			<-before
		}
		defer close(done)
		v.changing.Lock()
		defer v.changing.Unlock()
		err := v.delete(ctx)
		v.countDeletions(-1)
		if err != nil {
			kept, _, _ := a.deletedVMs().Find(v.name)
			v.recordOutcome(commandVMDelete, kept.StepID, err)
			v.logf("%s: %v", commandVMDelete, err)
			v.record("Could not delete the host VM: "+err.Error(), reason)
			return
		}
		a.dropVM(v)
		v.logf("%s: deleted the host VM", commandVMDelete)
		v.record("Deleted the host VM", reason)
	}()
}

// delete removes the VM and keeps that it is gone. One that names another enrolment as its owner, or none though it is
// whole, is not the VM Symphony knows: it is left alone. The caller holds changing.
func (v *machineVM) delete(ctx context.Context) error {
	kept, _, err := v.agent.deletedVMs().Find(v.name)
	if err != nil {
		return err
	}
	found, err := v.driver.Inspect(ctx)
	switch owner := found.Owner; {
	case err != nil:
		return err
	case found.Exists && owner == (hostvm.Owner{}) && !found.Unfinished:
		return errMadeByHand
	case owner.MachineID != "" && owner.MachineID != v.agent.machineID():
		return errors.New("the VM of that name on this machine was made for another pairing, so it is left alone")
	case owner.HostID != "" && owner.HostID != kept.HostID:
		return fmt.Errorf("the host VM %s on this machine is host %s's, not %s's", v.name, owner.HostID, kept.HostID)
	}
	v.doing("Deleting VM")
	defer v.doing("")
	if err := v.driver.Delete(ctx); err != nil {
		return err
	}
	kept.Gone = true
	return v.agent.deletedVMs().Keep(v.name, kept)
}

// dropVM forgets the VM, which is gone.
func (a *Agent) dropVM(gone *machineVM) {
	if gone.isFirst() {
		a.Board.FirstVMDeleted()
		return
	}
	a.machine.mu.Lock()
	a.machine.others = slices.DeleteFunc(a.machine.others, func(vm *machineVM) bool { return vm == gone })
	a.machine.mu.Unlock()
	a.Board.OtherVMDeleted(gone.name)
}

func (v *machineVM) countDeletions(change int) {
	v.agent.machine.mu.Lock()
	defer v.agent.machine.mu.Unlock()
	v.deletions += change
}

// interruptible is ctx for a change of the VM, which its deletion ends early (interrupt), until done is called. The caller
// holds changing.
func (v *machineVM) interruptible(ctx context.Context) (interruptible context.Context, done func()) {
	interruptible, cancel := context.WithCancel(ctx)
	v.agent.machine.mu.Lock()
	defer v.agent.machine.mu.Unlock()
	v.cancelChange = cancel
	return interruptible, cancel
}

// interrupt ends the change of the VM that is going, if any: a VM being deleted need not be made whole first.
func (v *machineVM) interrupt() {
	v.agent.machine.mu.Lock()
	defer v.agent.machine.mu.Unlock()
	if v.cancelChange != nil {
		v.cancelChange()
	}
}

// goneVMs are what a report says of the VMs that are gone, while Symphony names them.
func (a *Agent) goneVMs() []manifest.HostVM {
	kept, err := a.deletedVMs().All()
	if err != nil {
		a.Log.Print(err)
	}
	gone := []manifest.HostVM{}
	for name, vm := range kept {
		if vm.Gone && !vm.Settled {
			ended := &manifest.HostVMCommand{Type: commandVMDelete, OK: true, StepID: vm.StepID}
			gone = append(gone, manifest.HostVM{HostID: vm.HostID, Name: name, State: deletedVMState, Deleted: true, LastCommand: ended})
		}
	}
	slices.SortFunc(gone, func(one, other manifest.HostVM) int { return strings.Compare(one.Name, other.Name) })
	return gone
}

// settleDeletions takes what a report's answer says of deleted VMs: one it names no more is Symphony's no more either; and
// that the machine's first VM was deleted, for an agent that lost what it kept of it. A first VM that is there all the same
// is left as it is.
func (a *Agent) settleDeletions(ctx context.Context, answer channel.ReportAnswer) {
	kept, err := a.deletedVMs().All()
	if err != nil {
		return
	}
	for name, vm := range kept {
		named := slices.ContainsFunc(answer.HostVMs, func(answered channel.HostVMAnswer) bool { return answered.HostID == vm.HostID })
		switch {
		case !vm.Gone || vm.Settled || named:
			continue
		case name == hostvm.FirstName:
			vm.Settled = true
			err = a.deletedVMs().Keep(name, vm)
		default:
			err = a.deletedVMs().Forget(name)
		}
		if err != nil {
			a.Log.Print(err)
		}
	}
	if _, known := kept[hostvm.FirstName]; !answer.FirstVMDeleted || known {
		return
	}
	first := a.firstVM()
	if found, err := first.driver.Inspect(ctx); err != nil || found.Exists || found.LeftDisk != "" {
		return
	}
	if err := a.deletedVMs().Keep(hostvm.FirstName, state.DeletedVM{Gone: true, Settled: true}); err != nil {
		a.Log.Print(err)
		return
	}
	a.dropVM(first)
}
