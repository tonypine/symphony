package jobvm

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
)

// macOSPlaces is how many macOS VMs macOS runs at once on a Mac.
const macOSPlaces = 2

// places are the Mac's places for macOS VMs, which everything that starts one takes its own of: a job VM, the job copy's
// making and a ticket's VM. A VM that runs holds one by running, whoever started it; one that starts holds one from
// TakePlace on, so two starts at once never both find the last one free.
type places struct {
	mu       sync.Mutex
	starting map[string]bool
}

// TakePlace takes one of the Mac's places for VM name, which starts now: errTwoMacOSVMs with none free. The place is held
// until started is called, once the VM runs and holds it by that, or its start failed.
func (m *Machine) TakePlace(ctx context.Context, name string) (started func(), err error) {
	m.places.mu.Lock()
	defer m.places.mu.Unlock()
	vms, err := m.localVMs(ctx)
	if err != nil {
		return nil, fmt.Errorf("This Mac's VMs could not be read: %w", err)
	}
	holders, err := m.macOSRunning(ctx, vms)
	if err != nil {
		return nil, fmt.Errorf("This Mac's VMs could not be read: %w", err)
	}
	for starting := range m.places.starting {
		holders[starting] = true
	}
	delete(holders, name)
	if len(holders) >= macOSPlaces {
		return nil, errTwoMacOSVMs
	}
	if m.places.starting == nil {
		m.places.starting = map[string]bool{}
	}
	m.places.starting[name] = true
	return func() {
		m.places.mu.Lock()
		defer m.places.mu.Unlock()
		delete(m.places.starting, name)
	}, nil
}

// TakeTicketPlace is TakePlace for a ticket's VM, for which a job VM that is only kept, with no runner in it and none
// starting, goes: its repository's next job makes it again.
func (m *Machine) TakeTicketPlace(ctx context.Context, name string) (started func(), err error) {
	started, err = m.TakePlace(ctx, name)
	if errors.Is(err, errTwoMacOSVMs) && m.letIdleJobVMGo(ctx) {
		return m.TakePlace(ctx, name)
	}
	return started, err
}

// IsFull is whether err says that the Mac runs all the macOS VMs it can.
func IsFull(err error) bool { return errors.Is(err, errTwoMacOSVMs) }

// letIdleJobVMGo deletes the job VM when no runner is in it nor starts, and says whether it did. One that is being made or
// deleted is not idle.
func (m *Machine) letIdleJobVMGo(ctx context.Context) bool {
	if !m.lifecycle.TryLock() {
		return false
	}
	defer m.lifecycle.Unlock()
	return m.takeOut(ctx, func(vm *jobVM) string {
		if vm == nil || m.holdsRunner(vm) {
			return ""
		}
		return "a ticket's VM takes its place, and none of its runners is left"
	})
}

// holdsRunner is, under mu, whether a runner is in job VM vm or starts for it.
func (m *Machine) holdsRunner(vm *jobVM) bool {
	for _, kept := range m.runners {
		if kept.Repository == vm.repository && kept.Lost == "" {
			return true
		}
	}
	return false
}

// TicketPlaces is how many of the Mac's places tickets' VMs may have: all but those of macOS VMs that are neither a
// ticket's (whose names start with ticketPrefix) nor this machine's own, as a host VM's.
func (m *Machine) TicketPlaces(ctx context.Context, ticketPrefix string) (int, error) {
	vms, err := m.localVMs(ctx)
	if err != nil {
		return 0, err
	}
	holders, err := m.macOSRunning(ctx, vms)
	if err != nil {
		return 0, err
	}
	left := macOSPlaces
	for name := range holders {
		if !strings.HasPrefix(name, ticketPrefix) && !strings.HasPrefix(name, NamePrefix) && name != copyMakingName {
			left--
		}
	}
	return max(left, 0), nil
}

// macOSRunning are the names of the macOS VMs that run among vms, the Mac's VMs as they were read just before.
func (m *Machine) macOSRunning(ctx context.Context, vms map[string]string) (map[string]bool, error) {
	running := map[string]bool{}
	for name, state := range vms {
		if state != "running" {
			continue
		}
		system, err := m.vmSystem(ctx, name)
		if err != nil {
			// VMs come and go beside: one that is gone, or stopped, since vms was read runs no more.
			now, listErr := m.localVMs(ctx)
			if listErr != nil || now[name] == "running" {
				return nil, err
			}
			continue
		}
		if system == "darwin" {
			running[name] = true
		}
	}
	return running, nil
}

// UseCopy is the job copy a ticket's VM is cloned from: this agent's, else an older one that is whole, as the ticket's VM
// gets this agent's program at each start. It stays until done is called. With none its making starts, and the error says
// so.
func (m *Machine) UseCopy(ctx context.Context) (name string, done func(), err error) {
	m.copies.RLock()
	name, err = m.anyCopy(ctx)
	if err != nil {
		m.copies.RUnlock()
		return "", nil, err
	}
	return name, m.copies.RUnlock, nil
}

func (m *Machine) anyCopy(ctx context.Context) (string, error) {
	vms, err := m.localVMs(ctx)
	if err != nil {
		return "", fmt.Errorf("This Mac's VMs could not be read: %w", err)
	}
	ready := m.jobCopyReady(vms)
	if ready == nil {
		return m.jobCopyName(), nil
	}
	for name := range vms {
		// The one of this agent's name is there only while it is not whole.
		if strings.HasPrefix(name, JobCopyPrefix) && name != m.jobCopyName() && m.offered(name) != nil {
			return name, nil
		}
	}
	return "", ready
}

// Offered are the capabilities of the VMs cloned from the copy UseCopy answers, as its making read them in it; nil while
// there is none.
func (m *Machine) Offered(ctx context.Context) map[string]string {
	name, done, err := m.UseCopy(ctx)
	if err != nil {
		return nil
	}
	defer done()
	offered := m.offered(name)
	delete(offered, MacosVersionKey)
	return offered
}

func (m *Machine) offeredPath(copied string) string {
	return filepath.Join(m.vmFolder(), copied+".capabilities.json")
}

func (m *Machine) offered(copied string) map[string]string {
	data, err := os.ReadFile(m.offeredPath(copied))
	if err != nil {
		return nil
	}
	var offered map[string]string
	if json.Unmarshal(data, &offered) != nil {
		return nil
	}
	return offered
}

// CapabilitiesCommand is the command of this agent's program that prints, in the job copy's VM, what its clones offer a run.
const CapabilitiesCommand = "vm-capabilities"

// MacosVersionKey names the VM's macOS version among what CapabilitiesCommand prints. It is the Mac's own knowledge of its
// copy (MacosImage) and offered to no run.
const MacosVersionKey = "macos-version"

// readOffered keeps what the job copy's VM says its clones offer a run.
func (m *Machine) readOffered(ctx context.Context) error {
	said, err := m.Run.Run(ctx, nil, m.Tart, "exec", copyMakingName, "/usr/bin/sudo", "-n", agentProgram, CapabilitiesCommand)
	if err != nil {
		return fmt.Errorf("what the job copy offers a ticket's run could not be read: %w", err)
	}
	var offered map[string]string
	// Its last line: what the program logs comes before.
	lines := strings.Split(strings.TrimSpace(said), "\n")
	if err := json.Unmarshal([]byte(lines[len(lines)-1]), &offered); err != nil || len(offered) == 0 {
		return fmt.Errorf("what the job copy offers a ticket's run could not be read: it said %.200q", said)
	}
	data, err := json.Marshal(offered)
	if err != nil {
		return err
	}
	return writeWhole(m.offeredPath(m.jobCopyName()), data)
}
