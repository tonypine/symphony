//go:build !darwin && !linux

package machine

// BootID: no run's runner is on such a machine itself (a Windows machine's are in its Linux VMs), so nothing asks.
func BootID() string { return "" }
