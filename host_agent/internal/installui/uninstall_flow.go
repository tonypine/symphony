package installui

import (
	"context"
	"sync"

	"github.com/tonypine/symphony/host_agent/internal/status"
)

// Uninstaller runs the uninstall as administrator, removing the host VM too when withVM, telling
// report its events, until it ends: nil when it finished.
type Uninstaller func(ctx context.Context, withVM bool, report func(Event)) error

// UninstallFlow is the uninstall window's state: the host VM stays unless the person ticks it.
type UninstallFlow struct {
	Uninstall Uninstaller
	// Agent is the installed agent's status, which says what the host VM's removal erases.
	Agent func(ctx context.Context) (*status.Snapshot, error)
	// Changed is called, from any goroutine, when View changes.
	Changed func()

	mu      sync.Mutex
	running bool
	withVM  bool
	events  []Event
	err     error
	removed bool
	erases  string
}

// unknownOnVM is what the removal erases while no one said what lives on the host VM.
const unknownOnVM = "The host VM may hold an environment's data: what lives on it is not known. Removing it erases all of it."

// LookAtHostVM reads what the host VM's removal erases, before the agent that knows is removed.
func (f *UninstallFlow) LookAtHostVM(ctx context.Context) {
	erases := unknownOnVM
	if snapshot, err := f.Agent(ctx); err == nil {
		switch {
		case !snapshot.VM.Exists:
			erases = ""
		case snapshot.HostVM != nil:
			erases = snapshot.HostVM.RecreateErases
		}
	}
	f.mu.Lock()
	f.erases = erases
	f.mu.Unlock()
	f.changed()
}

// UninstallView is what the uninstall window shows now.
type UninstallView struct {
	Steps []Step
	// ChoiceOpen: the "Also remove the host VM" box can change (nothing ran, or it failed).
	ChoiceOpen bool
	// Warning is what the removal erases for good, with the VM ticked and something living on it: the
	// main button then says Erase.
	Warning string
	// Action is the main button: "Remove", "Erase", "Retry" or none.
	Action   string
	CanClose bool
	Removed  bool
}

// Start runs the uninstall, removing the host VM too when withVM.
func (f *UninstallFlow) Start(ctx context.Context, withVM bool) {
	f.mu.Lock()
	if f.running || f.removed {
		f.mu.Unlock()
		return
	}
	f.running, f.withVM, f.events, f.err = true, withVM, nil, nil
	f.mu.Unlock()
	f.changed()
	go func() {
		err := f.Uninstall(ctx, withVM, func(event Event) {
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
	switch {
	case f.running, f.removed:
	case f.err != nil:
		view.Action, view.ChoiceOpen = "Retry", true
	default:
		view.Action, view.ChoiceOpen = "Remove", true
		if withVM && f.erases != "" {
			view.Action, view.Warning = "Erase", f.erases
		}
	}
	return view
}

func (f *UninstallFlow) changed() {
	if f.Changed != nil {
		f.Changed()
	}
}
