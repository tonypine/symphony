//go:build !darwin

package machine

// kernelMemoryInUse: what /proc/meminfo or Windows says is exact here.
func kernelMemoryInUse() (uint64, bool) { return 0, false }

// kernelSwap: the swap is read from /proc on Linux, and not on Windows.
func kernelSwap() (used, swappedOut uint64, ok bool) { return 0, 0, false }
