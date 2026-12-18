package githubrunner

import (
	"context"
	"fmt"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// Metered is a Machine whose system has no limit to give a runner's memory, macOS's, and that can say how much each uses.
type Metered interface {
	UsedMB(ctx context.Context) (map[string]int, error)
}

// lookEvery is how often the VM's free memory is read, and lowLooks how many looks in a row have to find too little.
var lookEvery = 5 * time.Second

const lowLooks = 3

// WatchMemory ends, until ctx does, a job that uses more than a place while the VM runs out of memory: it would take the
// memory of the tickets beside it, which the system then slows or ends. A job over its place in a VM with room goes on. free is
// the VM's available memory and what has to stay free, both 0 while not known; a watch with no floor says once that it
// ends no job.
func (r *Runners) WatchMemory(ctx context.Context, free func() (availableMB, floorMB int)) {
	machine, ok := r.Machine.(Metered)
	if !ok {
		return
	}
	low, saidUnwatched := 0, false
	for {
		select {
		case <-ctx.Done():
			return
		case <-time.After(lookEvery):
		}
		available, floor := free()
		if floor <= 0 && !saidUnwatched {
			r.Log.Printf("no GitHub job is ended for memory: Symphony set no memory to keep free on the VM")
		}
		saidUnwatched = floor <= 0
		if available <= 0 || available >= floor {
			low = 0
			continue
		}
		if low++; low < lowLooks {
			continue
		}
		low = 0
		r.endLargest(ctx, machine, available)
	}
}

func (r *Runners) endLargest(ctx context.Context, machine Metered, available int) {
	most := r.MemoryMB()
	if most <= 0 {
		r.Log.Printf("the VM is out of memory, with %d MB free, and no GitHub job is ended: Symphony set no memory for a place", available)
		return
	}
	used, err := machine.UsedMB(ctx)
	if err != nil {
		r.Log.Printf("the memory of the GitHub jobs could not be read: %v", err)
		return
	}
	largest := ""
	for id, mb := range used {
		if mb > max(most, used[largest]) {
			largest = id
		}
	}
	if largest == "" {
		return
	}
	why := fmt.Sprintf("The VM was out of memory, with %d MB free, and the job used %d MB, above the %d MB of its place.", available, used[largest], most)
	r.end(ctx, largest, why)
}

// end ends runner id, whose job took what the VM needs, for why.
func (r *Runners) end(ctx context.Context, id, why string) {
	r.Log.Printf("ending GitHub runner %s: %s", id, why)
	// Kept before its processes end, so no report says first that it ended by itself.
	r.mu.Lock()
	set(&r.ended, id, manifest.GitHubRunner{ID: id, State: manifest.GitHubRunnerEnded, TookJob: true, Broke: true, Why: why})
	r.mu.Unlock()
	if err := r.remove(ctx, id); err != nil {
		r.Log.Printf("GitHub runner %s could not be ended: %v", id, err)
	}
	r.changed()
}
