package jobvm

import "golang.org/x/sys/unix"

// macMemoryMB is this Mac's memory (hw.memsize), 0 when it could not be read.
func macMemoryMB() int {
	size, err := unix.SysctlUint64("hw.memsize")
	if err != nil {
		return 0
	}
	return int(size >> 20)
}
