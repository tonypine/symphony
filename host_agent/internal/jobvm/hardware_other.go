//go:build !darwin

package jobvm

// macMemoryMB is unknown where there is no Mac: 0.
func macMemoryMB() int { return 0 }
