package docker

import (
	"context"
	"fmt"
	"strconv"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

const (
	// memoryCurrent is what the sandbox holds of the host's memory, in bytes, and memoryStat what it is made of
	// (cgroup v2).
	memoryCurrent = "/sys/fs/cgroup/memory.current"
	memoryStat    = "/sys/fs/cgroup/memory.stat"
	// memoryMarginMB is what a running sandbox keeps to grow in over what it uses, when another run takes its part of
	// the host's memory.
	memoryMarginMB = 512
)

// memoryUsedMB is what the ticket's sandbox uses of the host's memory, in MB, false when it can't be read. The files
// it read and has not touched since (inactive_file) are not counted: the system drops them when memory is asked for.
func memoryUsedMB(ctx context.Context, ticket string) (int, bool) {
	ctx, cancel := context.WithTimeout(ctx, controlTimeout)
	defer cancel()
	output, err := run(ctx, nil, nil, "exec", containerName(ticket), "cat", memoryCurrent, memoryStat)
	if err != nil {
		return 0, false
	}
	current, stat, _ := strings.Cut(string(output), "\n")
	used, err := strconv.Atoi(strings.TrimSpace(current))
	if err != nil {
		return 0, false
	}
	for _, line := range strings.Split(stat, "\n") {
		if bytes, found := strings.CutPrefix(line, "inactive_file "); found {
			if droppable, err := strconv.Atoi(strings.TrimSpace(bytes)); err == nil {
				used = max(used-droppable, 0)
			}
		}
	}
	return (used + 1<<20 - 1) >> 20, true
}

// MemoryNeededMB is sandbox.MemoryShares.
func (d *Driver) MemoryNeededMB(ctx context.Context, box sandbox.Sandbox) (int, bool) {
	services, held := d.heldServices(box.Key)
	if !held {
		return 0, false
	}
	used, read := memoryUsedMB(ctx, box.Key)
	if !read {
		return 0, false
	}
	servicesMB, err := services.servicesMemoryMB(ctx)
	if err != nil {
		return 0, false
	}
	return max(services.limits.MemoryReservationMB, used+servicesMB+memoryMarginMB), true
}

// HoldMemory is sandbox.MemoryShares. The sandbox keeps its reserve, or all of a part smaller than it.
func (d *Driver) HoldMemory(ctx context.Context, box sandbox.Sandbox, memoryMB int) error {
	d.agentMu.Lock()
	limits, held := d.limits[box.Key]
	if held {
		limits.MemoryMB, limits.MemoryReservationMB = memoryMB, min(limits.MemoryReservationMB, memoryMB)
		d.limits[box.Key] = limits
	}
	d.agentMu.Unlock()
	if !held {
		return fmt.Errorf("sandbox %s is not one this agent set up", box.Key)
	}
	services, _ := d.heldServices(box.Key)
	return services.resize(ctx)
}

// heldServices are the ticket's app services by the limits its sandbox is held to now, false for a sandbox this agent
// did not set up.
func (d *Driver) heldServices(ticket string) (appServices, bool) {
	d.agentMu.Lock()
	defer d.agentMu.Unlock()
	limits, held := d.limits[ticket]
	return appServices{ticket: ticket, limits: limits, images: d.serviceImages[ticket]}, held
}
