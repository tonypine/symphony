package state

import (
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"sync"
)

// DeletedVM is what a machine keeps of a host VM a person deleted for good, or asked to: from then on the agent never makes
// it, whatever it finds or doesn't find on the machine.
type DeletedVM struct {
	// HostID is the VM's host in Symphony, StepID the step that asked for the deletion.
	HostID string `json:"host_id"`
	StepID string `json:"step_id"`
	// Gone: the VM and all of its files are deleted. Until then the deletion is still to be carried out.
	Gone bool `json:"gone"`
	// Settled: Symphony named the VM no more after it was told the VM is gone.
	Settled bool `json:"settled"`
}

const deletedVMsFile = "deleted-vms.json"

// DeletedVMs are the DeletedVM of a machine by the VM's name, kept in the folder Dir.
type DeletedVMs struct {
	Dir string

	mu    sync.Mutex
	known map[string]DeletedVM
}

// load reads what an earlier agent kept, once. The caller holds mu.
func (d *DeletedVMs) load() error {
	if d.known != nil {
		return nil
	}
	known := map[string]DeletedVM{}
	data, err := os.ReadFile(filepath.Join(d.Dir, deletedVMsFile))
	if err == nil {
		err = json.Unmarshal(data, &known)
	} else if errors.Is(err, os.ErrNotExist) {
		err = nil
	}
	if err != nil {
		// Not taken for none: a deleted VM would be made again.
		return fmt.Errorf("which host VMs were deleted from this machine could not be read: %w", err)
	}
	d.known = known
	return nil
}

// Find is what is kept of the VM called name; false for one nobody deleted.
func (d *DeletedVMs) Find(name string) (DeletedVM, bool, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if err := d.load(); err != nil {
		return DeletedVM{}, false, err
	}
	found, deleted := d.known[name]
	return found, deleted, nil
}

// All are a copy of what is kept, by name.
func (d *DeletedVMs) All() (map[string]DeletedVM, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if err := d.load(); err != nil {
		return nil, err
	}
	return maps.Clone(d.known), nil
}

// Keep keeps deleted of the VM called name, on the disk before it answers.
func (d *DeletedVMs) Keep(name string, deleted DeletedVM) error {
	return d.change(func(known map[string]DeletedVM) { known[name] = deleted })
}

// Forget drops what is kept of the VM called name: a new VM may have the name.
func (d *DeletedVMs) Forget(name string) error {
	return d.change(func(known map[string]DeletedVM) { delete(known, name) })
}

func (d *DeletedVMs) change(change func(map[string]DeletedVM)) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	if err := d.load(); err != nil {
		return err
	}
	changed := maps.Clone(d.known)
	change(changed)
	if err := write(d.Dir, deletedVMsFile, changed); err != nil {
		return fmt.Errorf("keeping which host VMs were deleted from this machine: %w", err)
	}
	d.known = changed
	return nil
}
