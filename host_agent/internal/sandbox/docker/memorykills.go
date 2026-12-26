package docker

import (
	"context"
	"strconv"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// memoryEvents is the sandbox's own count of what its memory limit made the system do (cgroup v2).
const memoryEvents = "/sys/fs/cgroup/memory.events"

// countMemoryKills is how many processes of the ticket's sandbox the system has killed for its memory, false when the
// sandbox can't say.
func countMemoryKills(ctx context.Context, ticket string) (int, bool) {
	ctx, cancel := context.WithTimeout(ctx, controlTimeout)
	defer cancel()
	output, err := run(ctx, nil, nil, "exec", containerName(ticket), "cat", memoryEvents)
	if err != nil {
		return 0, false
	}
	return ParseMemoryKills(string(output))
}

// ParseMemoryKills is how many processes the system killed for memory by events, a control group's memory.events, false when
// it does not say.
func ParseMemoryKills(events string) (int, bool) {
	for _, line := range strings.Split(events, "\n") {
		if count, found := strings.CutPrefix(line, "oom_kill "); found {
			kills, err := strconv.Atoi(strings.TrimSpace(count))
			return kills, err == nil
		}
	}
	return 0, false
}

// startCountingMemoryKills takes the count a run starts from: the sandbox keeps it across its ticket's runs.
func (d *Driver) startCountingMemoryKills(ctx context.Context, ticket string) {
	kills, known := countMemoryKills(ctx, ticket)
	d.agentMu.Lock()
	defer d.agentMu.Unlock()
	delete(d.memoryStops, ticket)
	if !known {
		delete(d.memoryKills, ticket)
		return
	}
	set(&d.memoryKills, ticket, kills)
}

// StoppedForMemory is sandbox.MemoryKills: the sandbox StopForMemory ended, one the system ended whole, or one the system
// ended a process of, which only an agent that has run since the runner was started can tell from an earlier run's.
func (d *Driver) StoppedForMemory(ctx context.Context, box sandbox.Sandbox) (sandbox.MemoryStop, bool) {
	d.agentMu.Lock()
	stop, stopped := d.memoryStops[box.Key]
	before, counted := d.memoryKills[box.Key]
	limits := d.limits[box.Key]
	d.agentMu.Unlock()
	if stopped {
		return stop, true
	}
	if container, err := d.inspect(ctx, box.Key); err == nil && container != nil && container.State.Status == "exited" {
		if !container.State.OOMKilled {
			return sandbox.MemoryStop{}, false
		}
		return sandbox.MemoryStop{UsedMB: limits.MemoryMB, GuaranteedMB: limits.MemoryReservationMB}, true
	}
	if kills, known := countMemoryKills(ctx, box.Key); !counted || !known || kills <= before {
		return sandbox.MemoryStop{}, false
	}
	return sandbox.MemoryStop{UsedMB: limits.MemoryMB, GuaranteedMB: limits.MemoryReservationMB}, true
}
