package hyperv

import (
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/hostvm"
)

// Fleet is a Windows machine's VMs beside its First: each in a folder of its own (hostvm.FolderOf) with its disk,
// its seed and its address, on the first one's switch and NAT and made from the same image.
type Fleet struct {
	First *VM
	// Fetch downloads the image for them; nil is the first one's, which tells the bytes to its Stage.
	Fetch Fetcher
}

// List names the VMs the machine holds beside the first.
func (f Fleet) List() ([]string, error) { return hostvm.Names(f.First.Dir) }

// Open is the VM called name. The address it was made with stands; address is for one not made yet, and has to be
// free on the machine's subnet.
func (f Fleet) Open(name, address string) (hostvm.VM, error) {
	if err := hostvm.CheckName(name); err != nil {
		return nil, err
	}
	vm := *f.First
	vm.Name, vm.Dir, vm.Stage = name, hostvm.FolderOf(f.First.Dir, name), nil
	if f.Fetch != nil {
		vm.Fetch = f.Fetch
	}
	if noted := vm.notedAddress(); noted != "" && (address == "" || hostvm.Made(vm.Dir, name)) {
		address = noted
	}
	if err := f.checkAddress(name, address); err != nil {
		return nil, err
	}
	vm.Address = address
	return &vm, nil
}

func (f Fleet) checkAddress(name, address string) error {
	ip, err := netip.ParseAddr(address)
	if err != nil {
		return fmt.Errorf("the host VM %s has no address on this machine: %q", name, address)
	}
	last := ip.As16()[15]
	if !netip.MustParsePrefix(Subnet).Contains(ip) || last == 0 || last == 255 || address == GatewayAddress || address == GuestAddress {
		return fmt.Errorf("the host VM %s can't have the address %s: it is not a free one of %s", name, address, Subnet)
	}
	names, err := f.List()
	if err != nil {
		return err
	}
	for _, other := range names {
		taken := (&VM{Dir: hostvm.FolderOf(f.First.Dir, other)}).notedAddress()
		if other != name && taken == address {
			return fmt.Errorf("the host VM %s can't have the address %s: %s has it", name, address, other)
		}
	}
	return nil
}

func (v *VM) addressPath() string { return filepath.Join(v.Dir, "address") }

// notedAddress is the address the VM was made with; empty for the first one, whose is GuestAddress, and for one not
// made.
func (v *VM) notedAddress() string {
	data, _ := os.ReadFile(v.addressPath())
	return strings.TrimSpace(string(data))
}

// noteAddress keeps the address the VM is made with beside it: an agent that starts knows it before Symphony says
// so.
func (v *VM) noteAddress() error {
	if v.Name == hostvm.FirstName {
		return nil
	}
	if err := os.MkdirAll(v.Dir, 0o700); err != nil {
		return fmt.Errorf("the host VM's folder: %w", err)
	}
	if err := os.WriteFile(v.addressPath(), []byte(v.Address+"\n"), 0o600); err != nil {
		return fmt.Errorf("the host VM's address: %w", err)
	}
	return nil
}
