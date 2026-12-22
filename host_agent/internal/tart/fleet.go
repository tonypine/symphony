package tart

import "github.com/tonypine/symphony/host_agent/internal/hostvm"

// Fleet is a Mac's VMs beside its First: each a tart VM of its own name, its files in a folder of its own
// (hostvm.FolderOf) and its launchd job under a label of its own, cloned from the same image.
type Fleet struct{ First *VM }

// List names the VMs the Mac holds beside the first. A tart VM the agent did not make is none of them.
func (f Fleet) List() ([]string, error) { return hostvm.Names(f.First.Dir) }

// Open is the VM called name; tart's network gives it its address.
func (f Fleet) Open(name, _ string) (hostvm.VM, error) {
	if err := hostvm.CheckName(name); err != nil {
		return nil, err
	}
	vm := *f.First
	vm.Name, vm.Dir, vm.Stage = name, hostvm.FolderOf(f.First.Dir, name), nil
	return &vm, nil
}
