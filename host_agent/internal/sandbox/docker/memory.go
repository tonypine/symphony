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
	for _, line := range strings.Split(string(output), "\n") {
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
	if !known {
		delete(d.memoryKills, ticket)
		return
	}
	if d.memoryKills == nil {
		d.memoryKills = map[string]int{}
	}
	d.memoryKills[ticket] = kills
}

// MemoryKilledAt is sandbox.MemoryKills. An agent started since the runner was does not know the count it started from.
func (d *Driver) MemoryKilledAt(ctx context.Context, box sandbox.Sandbox) int {
	d.agentMu.Lock()
	before, counted := d.memoryKills[box.Key]
	limit := d.limits[box.Key].MemoryMB
	d.agentMu.Unlock()
	if !counted {
		return 0
	}
	if kills, known := countMemoryKills(ctx, box.Key); !known || kills <= before {
		return 0
	}
	return limit
}
