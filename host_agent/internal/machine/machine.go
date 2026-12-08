// Package machine reads what the host is and how much of it is in use, from /proc, /sys and the root
// filesystem, for the report. A Mac has no /proc: its memory comes from the kernel, and its CPU and
// memory use are not read.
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

// CPUTimes is the cumulative idle and total jiffies of /proc/stat's first line.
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

// Figures are the host's figures now; any it cannot read are zero.
type Figures struct {
	VCPU       int
	RAMGB      float64
	DiskGB     float64
	CPUPercent float64
	RAMUsedMB  float64
	DiskUsedGB float64
	DiskFreeGB float64
	// VMPlatform is the platform the host runs on (VMPlatformHyperV, VMPlatformOrbStack or
	// VMPlatformNone).
	VMPlatform string
}

// Read is the host's figures now.
func (s *Sampler) Read() Figures {
	figures := Figures{VCPU: runtime.NumCPU(), VMPlatform: readVMPlatform(s.Proc, s.Sys)}
	if file, err := os.Open(s.Proc + "/meminfo"); err == nil {
		total, available := ParseMeminfo(file)
		file.Close()
		figures.RAMGB = round(float64(total) / (1 << 20))
		figures.RAMUsedMB = round(float64(total-available) / (1 << 10))
	} else if total, ok := totalMemory(); ok {
		figures.RAMGB = round(float64(total) / (1 << 30))
	}
	if file, err := os.Open(s.Proc + "/stat"); err == nil {
		now, ok := ParseStat(file)
		file.Close()
		if ok {
			s.mu.Lock()
			if s.last != nil {
				figures.CPUPercent = CPUPercent(*s.last, now)
			}
			s.last = &now
			s.mu.Unlock()
		}
	}
	if total, used, ok := disk(s.Disk); ok {
		figures.DiskGB = round(float64(total) / (1 << 30))
		figures.DiskUsedGB = round(float64(used) / (1 << 30))
		figures.DiskFreeGB = round(float64(total-used) / (1 << 30))
	}
	return figures
}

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

// CPUPercent is the share of time not idle between two readings.
func CPUPercent(before, after CPUTimes) float64 {
	if after.Total <= before.Total || after.Idle < before.Idle {
		return 0
	}
	busy := float64((after.Total - before.Total) - (after.Idle - before.Idle))
	return round(100 * busy / float64(after.Total-before.Total))
}

func round(value float64) float64 { return math.Round(value*10) / 10 }
