// Package vmusage reads what a machine or a VM uses of its processor and memory, and whose use it is, for the record Symphony
// keeps of each (a history to choose a VM's size by, and to see what takes it).
//
// A Reader stays running beside the agent and asks the system's own counters: the whole VM each second, its processes each
// five. A Recorder keeps the readings by minute until a report took them. The VMs a Mac makes have no agent of their own that
// reports: Follower runs this package's reader in each, the agent's program under ReadCommand, and takes what it prints.
//
// A reading tells three uses apart (attribution): the work, what serves it, and everything else by name.
package vmusage

import (
	"context"
	"log"
	"math"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/machine"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// The time between two readings of the whole VM, and between two of its processes.
const (
	wholeInterval   = time.Second
	processInterval = 5 * time.Second
)

// Reading is one reading of a machine or a VM: of the whole, or of its processes. Its seconds are the recorder's to say.
// One with a Problem is no reading: it is what the reader in a VM could not read, for the Mac's log (Print).
type Reading struct {
	Cores     int                      `json:"cores"`
	MemoryMB  int                      `json:"memory_mb"`
	Whole     *manifest.WholeReading   `json:"whole,omitempty"`
	Processes *manifest.ProcessReading `json:"processes,omitempty"`
	Problem   string                   `json:"problem,omitempty"`
}

// Reader reads the machine it runs on.
type Reader struct {
	Log *log.Logger
	// WorkItemsOf tells the runs and the GitHub jobs of a Linux host apart; nil tells none.
	WorkItemsOf WorkItemsOf
}

// WorkItemsOf is whose each of containers (Docker's ids) is, one that is no run's and no GitHub job's left out; false while
// that is not known. It is asked with each reading of the processes, so it answers at once or soon.
type WorkItemsOf func(ctx context.Context, containers []string) (map[string]manifest.WorkItem, bool)

// Run calls taken with each reading, one at a time, until ctx ends.
func (r Reader) Run(ctx context.Context, taken func(Reading)) {
	processes := make(chan manifest.ProcessReading)
	go func() {
		defer close(processes)
		readProcesses(ctx, r.Log, r.WorkItemsOf, func(reading manifest.ProcessReading) {
			select {
			case processes <- reading:
			case <-ctx.Done():
			}
		})
	}()
	sampler := machine.New()
	ticker := time.NewTicker(wholeInterval)
	defer ticker.Stop()
	before := sampler.ReadCounters()
	size := Reading{Cores: machine.Cores(), MemoryMB: toMB(before.MemoryBytes)}
	open := processes
	for {
		select {
		case <-ctx.Done():
			for range processes {
				// Its programs are waited for.
			}
			return
		case reading, more := <-open:
			if !more {
				open = nil
				continue
			}
			taken(Reading{Cores: size.Cores, MemoryMB: size.MemoryMB, Processes: &reading})
		case <-ticker.C:
			now := sampler.ReadCounters()
			whole := wholeReading(size.Cores, before, now)
			before = now
			taken(Reading{Cores: size.Cores, MemoryMB: size.MemoryMB, Whole: &whole})
		}
	}
}

// wholeReading is what cores processors, the memory, the swap and the disk were used between two readings of the counters.
func wholeReading(cores int, before, now machine.Counters) manifest.WholeReading {
	var reading manifest.WholeReading
	if before.CPUKnown && now.CPUKnown {
		if busy, ok := machine.BusyShare(before.CPU, now.CPU); ok {
			used := roundHundredth(busy * float64(cores))
			reading.CPUCores = &used
		}
	}
	if now.MemoryKnown {
		used := toMB(now.MemoryUsedBytes)
		reading.MemoryMB = &used
	}
	if now.SwapKnown {
		held := toMB(now.SwapUsedBytes)
		reading.SwapMB = &held
		if before.SwapKnown && now.SwappedOutBytes >= before.SwappedOutBytes {
			written := roundHundredth(float64(now.SwappedOutBytes-before.SwappedOutBytes) / (1 << 20))
			reading.SwappedOutMB = &written
		}
	}
	if now.DiskKnown {
		free := roundHundredth(float64(now.DiskFreeBytes) / (1 << 30))
		reading.DiskFreeGB = &free
	}
	return reading
}

func toMB(bytes uint64) int { return int(math.Round(float64(bytes) / (1 << 20))) }
