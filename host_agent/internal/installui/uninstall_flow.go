package installui

import (
	"context"
	"strings"
	"sync"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/hostvm"
	"github.com/tonypine/symphony/host_agent/internal/status"
)

// VMRemoval is whether an uninstall removes the machine's host VMs too (What), what the person was told they hold, and
// the names of those beside the first that they were shown, comma separated (Others).
type VMRemoval struct{ What, Others string }

// The removals.
var (
	// KeepVM leaves the host VM, its disk and its network.
	KeepVM = VMRemoval{}
	// RemoveNoVM removes the network and what else there is: the person was shown no VM, so one that is
	// there after all is not removed.
	RemoveNoVM = VMRemoval{What: "none"}
	// RemoveEmptyVM removes a VM Symphony said holds nothing.
	RemoveEmptyVM = VMRemoval{What: "empty"}
	// EraseVM removes the VM whatever it holds: the person was shown that and pressed Erase.
	EraseVM = VMRemoval{What: "erase"}
)

// Uninstaller runs the uninstall as administrator, the host VM too as vm says, telling report its events,
// until it ends: nil when it finished.
type Uninstaller func(ctx context.Context, vm VMRemoval, report func(Event)) error

// UninstallFlow is the uninstall window's state: the host VM stays unless the person ticks it.
type UninstallFlow struct {
	Uninstall Uninstaller
	// Agent is the installed agent's status, which says whether there is a host VM and what it holds.
	Agent func(ctx context.Context) (*status.Snapshot, error)
	// Changed is called, from any goroutine, when View changes.
	Changed func()

	mu      sync.Mutex
	running bool
	withVM  bool
	events  []Event
	err     error
	removed bool
	onVM    onVM
}

// onVM is what is known of the host VM: how it may be removed, and what its removal deletes, empty for
// nothing. Its zero value is what is known before anyone was asked: nothing, so it may hold anything.
type onVM struct {
	removal VMRemoval
	deletes string
}

// unknownOnVM is what the removal deletes while no one said what the host VM holds.
const unknownOnVM = "Symphony can't tell what is on this VM. Everything on it is deleted, data included."

func (o onVM) known() onVM {
	if o.removal == KeepVM {
		return onVM{EraseVM, unknownOnVM}
	}
	return o
}

// readOnVM is what the agent's status says of the machine's host VMs: the removal goes by the one that holds the most,
// and says what it deletes of each.
func readOnVM(snapshot *status.Snapshot) onVM {
	first := readOnOneVM(snapshot.VM, snapshot.HostVM, snapshot.SymphonyReachable)
	if len(snapshot.OtherVMs) == 0 {
		return first
	}
	all := first.known()
	var names, deletes []string
	if all.deletes != "" {
		deletes = append(deletes, hostvm.FirstName+": "+all.deletes)
	}
	for _, other := range snapshot.OtherVMs {
		found := readOnOneVM(other.VM, other.HostVM, snapshot.SymphonyReachable).known()
		if found.removal == EraseVM || all.removal == RemoveNoVM {
			all.removal = found.removal
		}
		if found.deletes != "" {
			deletes = append(deletes, other.Name+": "+found.deletes)
		}
		names = append(names, other.Name)
	}
	all.removal.Others, all.deletes = strings.Join(names, ","), strings.Join(deletes, "\n")
	return all
}

// readOnOneVM is what is known of one host VM. That there is none, or nothing on it, counts only when it is said: by the
// agent that looked, and by a Symphony it reaches.
func readOnOneVM(vm status.VM, hostVM *status.HostVM, reachable bool) onVM {
	switch {
	case !vm.Looked:
		return onVM{}
	case !vm.Exists && !vm.LeftDisk:
		return onVM{removal: RemoveNoVM}
	case vm.LeftDisk || vm.State == status.ForeignVM || hostVM == nil || hostVM.Recreate == nil:
		return onVM{}
	}
	erasure := hostVM.Recreate
	switch {
	case erasure.Holds == channel.HoldsSomething:
		return onVM{EraseVM, erasure.Message}
	case erasure.Holds == channel.HoldsNothing && reachable:
		return onVM{RemoveEmptyVM, erasure.Message}
	}
	return onVM{}
}

// LookAtHostVM reads what the host VM holds from the agent, before the uninstall removes the agent that
// knows. An agent that does not answer takes nothing back of what it said the VM holds.
func (f *UninstallFlow) LookAtHostVM(ctx context.Context) {
	found := onVM{}
	snapshot, err := f.Agent(ctx)
	if err == nil {
		found = readOnVM(snapshot)
	}
	f.mu.Lock()
	if err == nil || f.onVM.removal.What != EraseVM.What {
		f.onVM = found
	}
	f.mu.Unlock()
	f.changed()
}

// UninstallView is what the uninstall window shows now.
type UninstallView struct {
	Steps []Step
	// ChoiceOpen: the "Also remove the host VM" box can change (nothing ran, or it failed).
	ChoiceOpen bool
	// Warning is what the removal deletes for good, with the VM ticked: the main button then says Erase,
	// unless the VM is known to hold nothing.
	Warning string
	// Action is the main button: "Remove", "Erase", "Retry" or none.
	Action   string
	CanClose bool
	Removed  bool
}

// Start runs the uninstall, removing the host VM too when withVM, unless what the VM holds is no longer what
// the window shows: it shows that then, for the person to press again.
func (f *UninstallFlow) Start(ctx context.Context, withVM bool) {
	f.mu.Lock()
	if f.running || f.removed {
		f.mu.Unlock()
		return
	}
	shown := f.onVM.known()
	f.running, f.withVM, f.events, f.err = true, withVM, nil, nil
	f.mu.Unlock()
	f.changed()
	go func() {
		removal := KeepVM
		if withVM {
			f.LookAtHostVM(ctx)
			f.mu.Lock()
			now := f.onVM.known()
			if now != shown {
				f.running = false
				f.mu.Unlock()
				f.changed()
				return
			}
			f.mu.Unlock()
			removal = shown.removal
		}
		err := f.Uninstall(ctx, removal, func(event Event) {
			f.mu.Lock()
			f.events = append(f.events, event)
			f.mu.Unlock()
			f.changed()
		})
		f.mu.Lock()
		f.running, f.err, f.removed = false, err, err == nil
		if err != nil && !failedIn(f.events) {
			f.events = append(f.events, Event{Kind: EventFailed, Text: err.Error()})
		}
		if err != nil && removal.What == RemoveNoVM.What {
			// There may be one after all (vmFound).
			f.onVM = onVM{}
		}
		f.mu.Unlock()
		f.changed()
	}()
}

func failedIn(events []Event) bool {
	for _, event := range events {
		if event.Kind == EventFailed {
			return true
		}
	}
	return false
}

// View is the window now; withVM is the box as it is, shown before anything ran.
func (f *UninstallFlow) View(withVM bool) UninstallView {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.running || f.removed {
		withVM = f.withVM
	}
	view := UninstallView{Steps: UninstallSteps(withVM, f.events), CanClose: !f.running, Removed: f.removed}
	if f.running || f.removed {
		return view
	}
	view.Action, view.ChoiceOpen = "Remove", true
	if f.err != nil {
		view.Action = "Retry"
	}
	if onVM := f.onVM.known(); withVM {
		view.Warning = onVM.deletes
		if onVM.removal.What == EraseVM.What {
			view.Action = "Erase"
		}
	}
	return view
}

func (f *UninstallFlow) changed() {
	if f.Changed != nil {
		f.Changed()
	}
}
