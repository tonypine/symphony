package machine

import (
	"encoding/binary"
	"syscall"
)

// kernelMemory is the host's memory, from the kernel: a Mac has no /proc. What is available is the share the kernel says
// is free when it weighs memory pressure (memory_pressure's "free percentage"): it counts what it can drop as free.
func kernelMemory() (memoryReading, bool) {
	value, err := syscall.Sysctl("hw.memsize")
	if err != nil {
		return memoryReading{}, false
	}
	// Sysctl answers the raw value as a string and drops its last byte when that is zero.
	raw := make([]byte, 8)
	copy(raw, value)
	reading := memoryReading{total: binary.LittleEndian.Uint64(raw)}
	if percent, err := syscall.SysctlUint32("kern.memorystatus_level"); err == nil && percent <= 100 {
		reading.available, reading.availableKnown = reading.total/100*uint64(percent), true
	}
	return reading, true
}

// kernelCPUTimes: a Mac's CPU use is not read.
func kernelCPUTimes() (CPUTimes, bool) { return CPUTimes{}, false }
