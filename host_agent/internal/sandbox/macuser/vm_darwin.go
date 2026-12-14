package macuser

import "golang.org/x/sys/unix"

// hostIsVM is macOS's kern.hv_vmm_present: 1 in a VM.
func hostIsVM() bool {
	present, err := unix.SysctlUint32("kern.hv_vmm_present")
	return err == nil && present == 1
}
