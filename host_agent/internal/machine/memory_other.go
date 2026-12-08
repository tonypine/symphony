//go:build !darwin && !windows

package machine

// kernelMemory: memory is read from /proc/meminfo here.
func kernelMemory() (memoryReading, bool) { return memoryReading{}, false }

// kernelCPUTimes: CPU times are read from /proc/stat here.
func kernelCPUTimes() (CPUTimes, bool) { return CPUTimes{}, false }
