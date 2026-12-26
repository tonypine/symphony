package agent

import (
	"context"
	"slices"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// memoryLookEvery is how often WatchMemory reads what the runs use, and outLooks how many looks in a row have to find
// none left.
var memoryLookEvery = 250 * time.Millisecond

const outLooks = 2

// memoryDivision is how the host's sandboxes share the memory it has for them (roomMB, and reservedMB of it for each run,
// as the latest run's spec said them): each run is guaranteed its reserve and may use all the others leave
// (sandbox.RunsMemory). among are the sandboxes it was last divided for, nil when one of them has to be given its own again.
type memoryDivision struct {
	roomMB     int
	reservedMB int
	among      []string
}

// divideMemory gives every sandbox a run is going in what it works by, when the driver's sandboxes share the host's
// memory. arriving is the spec of a run being started, whose sandbox is not made or not sized yet: what it works by is
// written into its limits, which the driver makes it with. Nil divides again for the sandboxes as they are. A spec that
// reserves nothing is of a Symphony that set the host no limits: its memory is its own, and nothing is shared.
func (r *Runs) divideMemory(ctx context.Context, arriving *sandbox.Spec) {
	driver, shares := r.Sandboxes.(sandbox.SharedMemory)
	if !shares {
		return
	}
	among := r.SandboxesWithGoingRun()
	r.divisionMu.Lock()
	defer r.divisionMu.Unlock()
	arrivingKey := ""
	if arriving != nil {
		if arriving.Limits.MemoryReservationMB <= 0 {
			return
		}
		arrivingKey = arriving.SandboxKey()
		r.division.roomMB, r.division.reservedMB = arriving.Limits.MemoryMB, arriving.Limits.MemoryReservationMB
		if !slices.Contains(among, arrivingKey) {
			among = append(among, arrivingKey)
			slices.Sort(among)
		}
	}
	if r.division.roomMB <= 0 || len(among) == 0 {
		r.division.among = among
		r.shared.Store(nil)
		return
	}
	shared := sandbox.ShareRoom(r.division.roomMB, r.division.reservedMB, len(among))
	if err := driver.HoldTogether(ctx, shared); err != nil {
		r.Log.Printf("the runs are not held together to %d MB of the host's memory: %v", shared.RoomMB, err)
	}
	r.shared.Store(&shared)
	r.division.among = among
	memory := shared.Each()
	for _, key := range among {
		if key == arrivingKey {
			continue
		}
		if err := driver.GiveMemory(ctx, sandbox.Sandbox{Key: key}, memory); err != nil {
			// One whose start is still being carried out has no container yet: it is given its own at the next reading.
			r.division.among = nil
			r.Log.Printf("sandbox %s not guaranteed %d MB of the host's memory yet: %v", key, memory.GuaranteedMB, err)
		}
	}
	if arriving != nil {
		arriving.Limits.MemoryMB, arriving.Limits.MemoryReservationMB, arriving.Limits.GoingRuns = memory.MostMB, memory.GuaranteedMB, memory.GoingRuns
	}
}

// divideMemoryAgain divides the memory again once the sandboxes with a run going are not the ones it was divided for: a
// run that ended guarantees nothing any more.
func (r *Runs) divideMemoryAgain(ctx context.Context) {
	going := r.SandboxesWithGoingRun()
	r.divisionMu.Lock()
	same := slices.Equal(going, r.division.among)
	r.divisionMu.Unlock()
	if !same {
		r.divideMemory(ctx, nil)
	}
}

// restoreMemoryRoom takes the memory the host's sandboxes share from the spec of a sandbox the agent held before it
// started: it is divided at its first reading of its runs.
func (r *Runs) restoreMemoryRoom(spec sandbox.Spec) {
	if spec.Limits.MemoryReservationMB <= 0 {
		return
	}
	r.divisionMu.Lock()
	defer r.divisionMu.Unlock()
	if spec.Limits.MemoryMB > r.division.roomMB {
		r.division.roomMB, r.division.reservedMB = spec.Limits.MemoryMB, spec.Limits.MemoryReservationMB
	}
}

// WatchMemory stops, until ctx does, the run furthest above what is guaranteed to it whenever the runs together left none
// of the memory the host has for them. The system would end the largest process of any of them, one of a run inside its
// guarantee included.
func (r *Runs) WatchMemory(ctx context.Context) {
	driver, shares := r.Sandboxes.(sandbox.SharedMemory)
	if !shares {
		return
	}
	out := 0
	for {
		select {
		case <-ctx.Done():
			return
		case <-time.After(memoryLookEvery):
		}
		shared := r.shared.Load()
		if shared == nil {
			out = 0
			continue
		}
		usedMB, read := driver.UsedTogetherMB()
		if !read || !shared.IsOut(usedMB) {
			out = 0
			continue
		}
		if out++; out < outLooks {
			continue
		}
		out = 0
		r.stopFurthestAbove(ctx, driver, *shared)
	}
}

func (r *Runs) stopFurthestAbove(ctx context.Context, driver sandbox.SharedMemory, shared sandbox.RunsMemory) {
	used, err := driver.UsedByRunMB(ctx)
	if err != nil {
		r.Log.Printf("the host is out of memory for its runs, and what each uses could not be read: %v", err)
		return
	}
	furthest, mostMB := "", shared.GuaranteedMB
	for _, key := range r.SandboxesWithGoingRun() {
		if used[key] > mostMB {
			furthest, mostMB = key, used[key]
		}
	}
	if furthest == "" {
		return
	}
	stopped, err := driver.StopForMemory(ctx, sandbox.Sandbox{Key: furthest}, mostMB)
	if err != nil {
		r.Log.Printf("the host is out of memory for its runs, and sandbox %s, which uses %d MB, could not be stopped: %v", furthest, mostMB, err)
		return
	}
	if !stopped {
		return
	}
	r.Log.Printf("the host was out of memory for its runs: sandbox %s was stopped, which used %d MB, above the %d MB guaranteed to it", furthest, mostMB, shared.GuaranteedMB)
	r.tellChanged()
}
