package machine

import (
	"bufio"
	"io"
	"os"
	"runtime"
	"strconv"
	"strings"
)

// Counters are a machine's own counters at one moment. A counter that only grows (CPU, SwappedOutBytes) says what was used
// between two readings, however short it was; a figure that could not be read is false in its Known.
type Counters struct {
	CPU      CPUTimes
	CPUKnown bool
	// MemoryBytes is what the machine has, MemoryUsedBytes what is in use of it less the file cache.
	MemoryBytes, MemoryUsedBytes uint64
	MemoryKnown                  bool
	// SwapUsedBytes is what the swap holds, SwappedOutBytes what was written to it since the machine started.
	SwapUsedBytes, SwappedOutBytes uint64
	SwapKnown                      bool
	DiskFreeBytes                  uint64
	DiskKnown                      bool
}

// Cores is how many processors the machine has.
func Cores() int { return runtime.NumCPU() }

// ReadCounters reads the machine's counters now. No program is started for it.
func (s *Sampler) ReadCounters() Counters {
	var read Counters
	read.CPU, read.CPUKnown = s.readCPUTimes()
	if memory, ok := s.readMemoryInUse(); ok {
		read.MemoryBytes, read.MemoryUsedBytes, read.MemoryKnown = memory.total, memory.total-min(memory.available, memory.total), true
	}
	read.SwapUsedBytes, read.SwappedOutBytes, read.SwapKnown = s.readSwap()
	if total, used, ok := disk(s.Disk); ok {
		read.DiskFreeBytes, read.DiskKnown = total-used, true
	}
	return read
}

// readMemoryInUse is readMemory with a figure exact to the page on a Mac, whose kernel's own share is a whole percent.
func (s *Sampler) readMemoryInUse() (memoryReading, bool) {
	reading, ok := s.readMemory()
	if used, known := kernelMemoryInUse(); ok && known && used <= reading.total {
		reading.available, reading.availableKnown = reading.total-used, true
	}
	return reading, ok && reading.availableKnown
}

// readSwap reads /proc, or asks the kernel where there is none.
func (s *Sampler) readSwap() (used, swappedOut uint64, ok bool) {
	memory, err := os.Open(s.Proc + "/meminfo")
	if err != nil {
		return kernelSwap()
	}
	defer memory.Close()
	pages, err := os.Open(s.Proc + "/vmstat")
	if err != nil {
		return 0, 0, false
	}
	defer pages.Close()
	sizes, counts := readNamedNumbers(memory), readNamedNumbers(pages)
	return (sizes["SwapTotal:"] - min(sizes["SwapFree:"], sizes["SwapTotal:"])) << 10, counts["pswpout"] * uint64(os.Getpagesize()), true
}

// readNamedNumbers are the lines "name number" of r, as /proc/meminfo, /proc/vmstat and a cgroup's files have them.
func readNamedNumbers(r io.Reader) map[string]uint64 {
	numbers := map[string]uint64{}
	scanner := bufio.NewScanner(r)
	for scanner.Scan() {
		if fields := strings.Fields(scanner.Text()); len(fields) >= 2 {
			if value, err := strconv.ParseUint(fields[1], 10, 64); err == nil {
				numbers[fields[0]] = value
			}
		}
	}
	return numbers
}

// ReadNamedNumbers are the numbers of the file at path, a line "name number" each; nil for one that can't be read.
func ReadNamedNumbers(path string) map[string]uint64 {
	file, err := os.Open(path)
	if err != nil {
		return nil
	}
	defer file.Close()
	return readNamedNumbers(file)
}
