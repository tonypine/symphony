//go:build !darwin && !windows

package machine

// totalMemory is read from /proc/meminfo elsewhere.
func totalMemory() (uint64, bool) { return 0, false }
