// Package machine reads what the host is and how much of it is in use, from /proc, /sys and the root
// filesystem, for the report. Windows and a Mac have no /proc: Windows answers its CPU times and
// memory use itself (GetSystemTimes, GlobalMemoryStatusEx), and a Mac's kernel its CPU ticks, its memory and how much
// of it is available.
package machine

import (
	"bufio"
	"io"
	"math"
	"os"
	"runtime"
	"strconv"
	"strings"
	"sync"
)

// CPUTimes is the cumulative idle and total CPU time, in the platform's ticks: the jiffies of
// /proc/stat's first line, a Mac's kernel's, or Windows' 100 ns units.
type CPUTimes struct {
	Idle  uint64
	Total uint64
}

// Sampler keeps the last CPU reading, so each report's CPU use covers the time since the last. It
// is safe to Read from several goroutines (a pass's report and the heartbeat).
type Sampler struct {
	Proc string
	Sys  string
	Disk string
	mu   sync.Mutex
	last *CPUTimes
}

// New samples the host's /proc and its root filesystem.
func New() *Sampler { return &Sampler{Proc: "/proc", Sys: "/sys", Disk: "/"} }

// Figures are the host's figures now. How much is in use is nil where it was not read, since a zero would say idle; a size
// not read is zero, which no host has.
type Figures struct {
	VCPU   int
	RAMGB  float64
	DiskGB float64
	// CPUPercent covers the time since the last Read: nil at the first.
	CPUPercent *float64
	RAMUsedMB  *float64
	// RAMAvailableMB is the memory new work may still have, zero where it can't be read.
	RAMAvailableMB float64
	DiskUsedGB     *float64
	DiskFreeGB     float64
	// VMPlatform is the platform the host runs on (VMPlatformHyperV, VMPlatformOrbStack or
	// VMPlatformNone).
	VMPlatform string
}

// DiskGB is the size of the host's file system, 0 when it can't be read.
func DiskGB() float64 {
	total, _, ok := disk("/")
	if !ok {
		return 0
	}
	return float64(total) / (1 << 30)
}

// DiskFreeGB is what is free of the host's file system, 0 when it can't be read.
func DiskFreeGB() float64 {
	total, used, _ := disk("/")
	return float64(total-used) / (1 << 30)
}

// Read is the host's figures now.
func (s *Sampler) Read() Figures {
	figures := Figures{VCPU: runtime.NumCPU(), VMPlatform: readVMPlatform(s.Proc, s.Sys)}
	if memory, ok := s.readMemory(); ok {
		figures.setMemory(memory)
	}
	if now, ok := s.readCPUTimes(); ok {
		s.mu.Lock()
		if s.last != nil {
			if percent, ok := CPUPercent(*s.last, now); ok {
				figures.CPUPercent = &percent
			}
		}
		s.last = &now
		s.mu.Unlock()
	}
	if total, used, ok := disk(s.Disk); ok {
		figures.DiskGB = round(float64(total) / (1 << 30))
		inUse := round(float64(used) / (1 << 30))
		figures.DiskUsedGB = &inUse
		figures.DiskFreeGB = round(float64(total-used) / (1 << 30))
	}
	return figures
}

// memoryReading is the host's memory and how much of it is available, in bytes; availableKnown is
// false where the platform does not say.
type memoryReading struct {
	total          uint64
	available      uint64
	availableKnown bool
}

// AvailableMB is the memory new work may still have on this machine, 0 where it can't be read.
func AvailableMB() int {
	memory, ok := (&Sampler{Proc: "/proc"}).readMemory()
	if !ok || !memory.availableKnown {
		return 0
	}
	return int(memory.available >> 20)
}

// readMemory reads /proc/meminfo, or asks the kernel where there is none.
func (s *Sampler) readMemory() (memoryReading, bool) {
	file, err := os.Open(s.Proc + "/meminfo")
	if err != nil {
		return kernelMemory()
	}
	defer file.Close()
	total, available := ParseMeminfo(file)
	return memoryReading{total: total << 10, available: available << 10, availableKnown: true}, true
}

// setMemory sets the figures' memory and, when it is known, how much of it is used.
func (f *Figures) setMemory(memory memoryReading) {
	f.RAMGB = round(float64(memory.total) / (1 << 30))
	if memory.availableKnown && memory.available <= memory.total {
		used := round(float64(memory.total-memory.available) / (1 << 20))
		f.RAMUsedMB = &used
		f.RAMAvailableMB = round(float64(memory.available) / (1 << 20))
	}
}

// readCPUTimes reads /proc/stat, or asks the kernel where there is none.
func (s *Sampler) readCPUTimes() (CPUTimes, bool) {
	file, err := os.Open(s.Proc + "/stat")
	if err != nil {
		return kernelCPUTimes()
	}
	defer file.Close()
	return ParseStat(file)
}

// SystemTimesCPUTimes is the CPU times of Windows' GetSystemTimes: its kernel time counts the idle
// time too, so the total is kernel and user time.
func SystemTimesCPUTimes(idle, kernel, user uint64) CPUTimes {
	return CPUTimes{Idle: idle, Total: kernel + user}
}

// FiletimeTicks is a Windows FILETIME's two halves as one count of 100 ns ticks.
func FiletimeTicks(high, low uint32) uint64 { return uint64(high)<<32 | uint64(low) }

// ParseMeminfo is MemTotal and MemAvailable in kB.
func ParseMeminfo(r io.Reader) (total, available uint64) {
	scanner := bufio.NewScanner(r)
	for scanner.Scan() {
		fields := strings.Fields(scanner.Text())
		if len(fields) < 2 {
			continue
		}
		value, err := strconv.ParseUint(fields[1], 10, 64)
		if err != nil {
			continue
		}
		switch fields[0] {
		case "MemTotal:":
			total = value
		case "MemAvailable:":
			available = value
		}
	}
	if available > total {
		available = total
	}
	return total, available
}

// ParseStat is the cumulative CPU times of /proc/stat's "cpu" line.
func ParseStat(r io.Reader) (CPUTimes, bool) {
	scanner := bufio.NewScanner(r)
	for scanner.Scan() {
		fields := strings.Fields(scanner.Text())
		if len(fields) < 5 || fields[0] != "cpu" {
			continue
		}
		var times CPUTimes
		for index, field := range fields[1:] {
			value, err := strconv.ParseUint(field, 10, 64)
			if err != nil {
				return CPUTimes{}, false
			}
			times.Total += value
			// idle and iowait
			if index == 3 || index == 4 {
				times.Idle += value
			}
		}
		return times, true
	}
	return CPUTimes{}, false
}

// CPUPercent is BusyShare in percent.
func CPUPercent(before, after CPUTimes) (float64, bool) {
	busy, ok := BusyShare(before, after)
	return round(100 * busy), ok
}

// BusyShare is the share, 0 to 1, of time not idle between two readings; false when no time passed between them, or the host
// counts from zero again.
func BusyShare(before, after CPUTimes) (float64, bool) {
	if after.Total <= before.Total || after.Idle < before.Idle || after.Idle-before.Idle > after.Total-before.Total {
		return 0, false
	}
	busy := float64((after.Total - before.Total) - (after.Idle - before.Idle))
	return busy / float64(after.Total-before.Total), true
}

func round(value float64) float64 { return math.Round(value*10) / 10 }

// FileSystemUse is what a file system holds and the most it can, in bytes and in files (inodes).
type FileSystemUse struct {
	UsedBytes, SizeBytes, UsedInodes, Inodes int64
}
