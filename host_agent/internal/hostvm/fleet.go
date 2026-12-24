package hostvm

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
)

// VM is one host VM of a machine, as its hypervisor drives it: hyperv.VM on a Windows machine, tart.VM on a
// Mac. A VM's calls change that VM only; what the machine's VMs share (the network, the image) is made once
// and kept.
type VM interface {
	LockDown(ctx context.Context) error
	// GuestPlatform is the platform the VM runs (PlatformLinux, PlatformMacOS), which its enrolment's user
	// data is for.
	GuestPlatform() string
	EnsureNetwork(ctx context.Context) error
	FetchImage(ctx context.Context) error
	EnsureAutoStart(ctx context.Context) error
	Inspect(ctx context.Context) (State, error)
	Create(ctx context.Context, provisioning Provisioning, settings Settings, owner Owner) error
	Restart(ctx context.Context) error
	// Stop shuts the VM down, and it stays so: neither the machine's start nor the agent's starts it again
	// (State.Stopped) until Start.
	Stop(ctx context.Context) error
	Start(ctx context.Context) error
	Recreate(ctx context.Context, provisioning Provisioning, settings Settings, owner Owner) error
	// Delete removes the VM for good, whatever it holds: its disk, its files here, what starts it and the address kept for
	// it. What the machine's VMs share stays. One that is gone, in part or whole, is no error.
	Delete(ctx context.Context) error
	SetOwner(ctx context.Context, owner Owner) error
	Finished() error
	// Hardware is which hardware the machine is, the same through a new pairing.
	Hardware(ctx context.Context) (string, error)
	Reconfigure(ctx context.Context, settings Settings) error
	RemoveSeed(ctx context.Context) error
}

// Fleet is the VMs a machine holds beside its first one.
type Fleet interface {
	// List names those this machine's agent made, or began to make.
	List() ([]string, error)
	// Open is the VM called name, made or not, at address: where the machine gives its VMs fixed addresses, and
	// empty for the one the VM has.
	Open(name, address string) (VM, error)
}

// FirstName is the machine's first VM, the only one an agent from before several VMs knows.
const FirstName = "symphony-host"

// validName is what a VM can be called: it names folders, files, launchd jobs and hypervisors' VMs.
var validName = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$`)

// CheckName refuses a name no VM beside the first can have.
func CheckName(name string) error {
	if !validName.MatchString(name) || name == FirstName {
		return fmt.Errorf("%q can't name another host VM: lowercase letters, digits and hyphens, at most 40", name)
	}
	return nil
}

// FolderOf is the folder of the VM called name, beside the first VM's files in dir. A version of the agent from
// before several VMs never looks there.
func FolderOf(dir, name string) string { return filepath.Join(dir, "vms", name) }

// madeFiles end the names of the files that say a VM is there, or was begun: its disk, its owner, its making and
// its stop.
var madeFiles = []string{".vhdx", ".owner", ".making", ".stopped"}

// Names are the VMs that have a folder in dir (FolderOf) holding something of one. A VM a person made by hand has
// none, so it is never taken for the agent's.
func Names(dir string) ([]string, error) {
	entries, err := os.ReadDir(filepath.Join(dir, "vms"))
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("the machine's other host VMs: %w", err)
	}
	var names []string
	for _, entry := range entries {
		if CheckName(entry.Name()) == nil && Made(FolderOf(dir, entry.Name()), entry.Name()) {
			names = append(names, entry.Name())
		}
	}
	return names, nil
}

// Made says whether folder holds something of the VM called name.
func Made(folder, name string) bool {
	for _, end := range madeFiles {
		if _, err := os.Stat(filepath.Join(folder, name+end)); err == nil {
			return true
		}
	}
	return false
}

// RemoveFiles removes what the machine keeps in dir of the VM called name, once the hypervisor has it no more: the folder
// of a VM beside the first (FolderOf); of the first, whose folder is the machine's, only files.
func RemoveFiles(dir, name string, files ...string) error {
	if name != FirstName {
		return os.RemoveAll(dir)
	}
	var failed error
	for _, file := range append(files, StopIn(dir, name).Path, MakingIn(dir, name).Path) {
		if err := os.Remove(file); err != nil && !errors.Is(err, os.ErrNotExist) {
			failed = errors.Join(failed, err)
		}
	}
	return failed
}

// Stop is the file that is there while the VM is stopped on purpose: the agent leaves such a VM as it is.
type Stop struct{ Path string }

// StopIn is the Stop of the VM called name whose folder is dir.
func StopIn(dir, name string) Stop { return Stop{filepath.Join(dir, name+".stopped")} }

// Note says the VM is stopped until Forget.
func (s Stop) Note() error {
	if err := os.MkdirAll(filepath.Dir(s.Path), 0o700); err != nil {
		return fmt.Errorf("noting that the host VM is stopped: %w", err)
	}
	if err := os.WriteFile(s.Path, []byte("The host VM was stopped from Symphony: it is started from there too.\n"), 0o600); err != nil {
		return fmt.Errorf("noting that the host VM is stopped: %w", err)
	}
	return nil
}

// Noted says whether the VM is stopped on purpose.
func (s Stop) Noted() bool {
	_, err := os.Stat(s.Path)
	return err == nil
}

// Forget says the VM may run.
func (s Stop) Forget() error {
	if err := os.Remove(s.Path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("noting that the host VM is started: %w", err)
	}
	return nil
}
