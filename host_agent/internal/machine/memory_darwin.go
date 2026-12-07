package machine

import (
	"encoding/binary"
	"syscall"
)

// totalMemory is the host's memory in bytes, from the kernel: a Mac has no /proc.
func totalMemory() (uint64, bool) {
	value, err := syscall.Sysctl("hw.memsize")
	if err != nil {
		return 0, false
	}
	// Sysctl answers the raw value as a string and drops its last byte when that is zero.
	raw := make([]byte, 8)
	copy(raw, value)
	return binary.LittleEndian.Uint64(raw), true
}
