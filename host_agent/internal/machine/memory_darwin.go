package machine

import (
	"encoding/binary"
	"syscall"
)

// kernelMemory is the host's memory, from the kernel: a Mac has no /proc. Its use is not read.
func kernelMemory() (memoryReading, bool) {
	value, err := syscall.Sysctl("hw.memsize")
	if err != nil {
		return memoryReading{}, false
	}
	// Sysctl answers the raw value as a string and drops its last byte when that is zero.
	raw := make([]byte, 8)
	copy(raw, value)
	return memoryReading{total: binary.LittleEndian.Uint64(raw)}, true
}

// kernelCPUTimes: a Mac's CPU use is not read.
func kernelCPUTimes() (CPUTimes, bool) { return CPUTimes{}, false }
