package vmusage

import (
	"context"
	"log"
	"os"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// readProcesses calls taken with a reading of the processes each processInterval, until ctx ends.
func readProcesses(ctx context.Context, _ *log.Logger, taken func(manifest.ProcessReading)) {
	reader := linuxProcesses{proc: "/proc", cgroups: "/sys/fs/cgroup", pageBytes: os.Getpagesize()}
	ticker := time.NewTicker(processInterval)
	defer ticker.Stop()
	for {
		if reading, ok := reader.read(time.Now()); ok {
			taken(reading)
		}
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}
