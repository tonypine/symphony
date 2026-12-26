package agent

import (
	"context"
	"slices"

	"github.com/tonypine/symphony/host_agent/internal/capacity"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// memoryShare is how the host's sandboxes share the memory it has for them (roomMB, as the latest run's spec said it):
// one alone has all of it, and while several have a run going each is held to its part (capacity.FairShares). among
// are the sandboxes the parts were last worked out for, and parts what each was given.
type memoryShare struct {
	roomMB int
	among  []string
	parts  map[string]int
}

// shareMemory holds every sandbox a run is going in to its part of the host's memory, when the driver's sandboxes
// share it. arriving is the spec of a run being started, whose sandbox is not made or not sized yet: its part is
// written into its limits, which the driver makes it with. Nil works the parts out again for the sandboxes as they
// are. A spec that reserves nothing is of a Symphony that set the host no limits: its memory is its own, and nothing
// is shared.
func (r *Runs) shareMemory(ctx context.Context, arriving *sandbox.Spec) {
	driver, shares := r.Sandboxes.(sandbox.MemoryShares)
	if !shares {
		return
	}
	going := r.SandboxesWithGoingRun()
	r.shareMu.Lock()
	defer r.shareMu.Unlock()
	if arriving != nil {
		if arriving.Limits.MemoryReservationMB <= 0 {
			return
		}
		r.share.roomMB = arriving.Limits.MemoryMB
	}
	if r.share.roomMB <= 0 {
		return
	}
	room := r.share.roomMB
	parts := map[string]int{}
	var resized []string
	var floors []int
	for _, key := range going {
		if arriving != nil && key == arriving.SandboxKey() {
			continue
		}
		needed, read := driver.MemoryNeededMB(ctx, sandbox.Sandbox{Key: key})
		if !read {
			// A sandbox whose start is being carried out keeps the part that start gave it.
			parts[key] = r.share.parts[key]
			room -= parts[key]
			continue
		}
		resized, floors = append(resized, key), append(floors, needed)
	}
	if arriving != nil {
		floors = append(floors, arriving.Limits.MemoryReservationMB)
	}
	goingRuns := len(going)
	if arriving != nil && !slices.Contains(going, arriving.SandboxKey()) {
		goingRuns++
	}
	fair := capacity.FairShares(room, floors)
	for index, key := range resized {
		parts[key] = fair[index]
		if err := driver.HoldMemory(ctx, sandbox.Sandbox{Key: key}, fair[index], goingRuns); err != nil {
			r.Log.Printf("sandbox %s not held to %d MB of the host's memory: %v", key, fair[index], err)
		}
	}
	if arriving != nil {
		part := fair[len(fair)-1]
		parts[arriving.SandboxKey()] = part
		arriving.Limits.MemoryMB, arriving.Limits.GoingRuns = part, goingRuns
		if !slices.Contains(going, arriving.SandboxKey()) {
			going = append(going, arriving.SandboxKey())
			slices.Sort(going)
		}
	}
	r.share.among, r.share.parts = going, parts
}

// shareMemoryAgain works the parts out again once the sandboxes with a run going are not the ones they were worked
// out for: a run that ended gives its part back to the others.
func (r *Runs) shareMemoryAgain(ctx context.Context) {
	going := r.SandboxesWithGoingRun()
	r.shareMu.Lock()
	same := slices.Equal(going, r.share.among)
	r.shareMu.Unlock()
	if !same {
		r.shareMemory(ctx, nil)
	}
}

// restoreMemoryRoom takes the room the host's sandboxes share from the spec of a sandbox the agent held before it
// started: the parts are worked out again at its first reading of its runs.
func (r *Runs) restoreMemoryRoom(spec sandbox.Spec) {
	if spec.Limits.MemoryReservationMB <= 0 {
		return
	}
	r.shareMu.Lock()
	defer r.shareMu.Unlock()
	r.share.roomMB = max(r.share.roomMB, spec.Limits.MemoryMB)
}
