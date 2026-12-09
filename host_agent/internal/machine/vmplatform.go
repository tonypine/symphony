package machine

import (
	"os"
	"path/filepath"
	"strings"
)

// The platforms a host runs on, as its report names them (Figures.VMPlatform): a Linux host VM on
// a Windows machine's Hyper-V, a Linux VM in OrbStack on a Mac, or neither. Symphony places the
// runs that prefer one (an Android emulator's) by it.
const (
	VMPlatformHyperV   = "hyperv"
	VMPlatformOrbStack = "orbstack"
	VMPlatformNone     = "none"
)

// VMPlatform is the platform a host runs on, from its kernel's release (OrbStack's kernel names
// itself) and its firmware's system vendor (Hyper-V's is Microsoft's).
func VMPlatform(kernelRelease, systemVendor string) string {
	switch {
	case strings.Contains(kernelRelease, "orbstack"):
		return VMPlatformOrbStack
	case strings.TrimSpace(systemVendor) == "Microsoft Corporation":
		return VMPlatformHyperV
	}
	return VMPlatformNone
}

// readVMPlatform reads the kernel's release under proc and the system vendor under sys; what it
// cannot read is empty.
func readVMPlatform(proc, sys string) string {
	read := func(root string, path ...string) string {
		if root == "" {
			return ""
		}
		data, _ := os.ReadFile(filepath.Join(append([]string{root}, path...)...))
		return string(data)
	}
	return VMPlatform(read(proc, "sys", "kernel", "osrelease"), read(sys, "class", "dmi", "id", "sys_vendor"))
}
