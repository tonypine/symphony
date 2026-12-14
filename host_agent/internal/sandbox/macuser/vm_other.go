//go:build !darwin && !windows

package macuser

// hostIsVM is false off macOS, where the desktop user is never readied.
func hostIsVM() bool { return false }
