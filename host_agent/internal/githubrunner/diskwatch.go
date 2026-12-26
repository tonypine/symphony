package githubrunner

import (
	"context"
	"fmt"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/capacity"
)

// DiskMetered is a Machine whose jobs can write to the VM's own disk with no limit, and that can say how many bytes each
// running one has there, beside its capped disks (disks.go).
type DiskMetered interface {
	WrittenBytes(ctx context.Context) (map[string]int64, error)
	// NoteUse has the machine read how full the capped disks are and what memory each job uses, for what it says of a runner
	// that ended (Found.Disks, Found.MemoryKill).
	NoteUse()
}

// diskLookEvery is how often the VM's free disk is read, which costs nothing: a job can write gigabytes a second.
var diskLookEvery = 2 * time.Second

const (
	// measureEvery is how often what the jobs wrote is measured while there is room: that walks their files.
	measureEvery = time.Minute
	// leastWrittenGB is the least a job wrote to be what fills the disk.
	leastWrittenGB = 1
)

// WatchDisk ends, until ctx does, the job that writes most to the VM's own disk once less is free than has to stay so
// (capacity.DiskFloorGB): the tickets beside it and the VM's system need that room. read is the size of the VM's disk and
// what is free of it, 0 when they can't be read. Each look has the machine read how full the jobs' own disks are, and their memory, too.
func (r *Runners) WatchDisk(ctx context.Context, read func() (sizeGB, freeGB float64)) {
	machine, ok := r.Machine.(DiskMetered)
	if !ok {
		return
	}
	watch := &diskWatch{runners: r, machine: machine}
	for {
		machine.NoteUse()
		sizeGB, freeGB := read()
		watch.look(ctx, sizeGB, freeGB)
		select {
		case <-ctx.Done():
			return
		case <-time.After(diskLookEvery):
		}
	}
}

type diskWatch struct {
	runners *Runners
	machine DiskMetered
	// before is what each job had written when the VM last had room, measured at measuredAt. One it does not name wrote all
	// it has since, so a job that filled the disk between two looks, or before the agent started, is found too.
	before     map[string]int64
	measuredAt time.Time
	// said are the reasons logged for ending no job, each once until there is room.
	said map[string]bool
}

func (w *diskWatch) look(ctx context.Context, sizeGB, freeGB float64) {
	if sizeGB <= 0 {
		w.sayOnce("unknown", "no GitHub job is ended for disk: the VM's could not be read")
		return
	}
	if freeGB >= capacity.DiskFloorGB(sizeGB) {
		w.said = nil
		if time.Since(w.measuredAt) < measureEvery {
			return
		}
		w.measuredAt = time.Now()
		if written, err := w.machine.WrittenBytes(ctx); err != nil {
			w.runners.Log.Printf("what the GitHub jobs wrote could not be read: %v", err)
		} else {
			w.before = written
		}
		return
	}
	written, err := w.machine.WrittenBytes(ctx)
	if err != nil {
		w.sayOnce("unmeasured", fmt.Sprintf("the VM is almost out of disk, with %.1f GB free, and what the GitHub jobs wrote could not be read: %v", freeGB, err))
		return
	}
	writer, most := "", int64(0)
	for id, bytes := range written {
		if since := bytes - w.before[id]; since > most {
			writer, most = id, since
		}
	}
	if most < leastWrittenGB<<30 {
		w.sayOnce("none wrote", fmt.Sprintf("the VM is almost out of disk, with %.1f GB free, and no GitHub job is ended: none wrote %d GB outside its disks since there was room", freeGB, leastWrittenGB))
		return
	}
	w.runners.end(ctx, writer, fmt.Sprintf("The VM was almost out of disk, with %.1f GB free, and the job wrote %.1f GB to its work folder, /tmp or its system.", freeGB, inGB(most)))
}

// sayOnce logs text, why no job is ended, unless that reason was logged since there was room.
func (w *diskWatch) sayOnce(reason, text string) {
	if !w.said[reason] {
		w.runners.Log.Print(text)
		set(&w.said, reason, true)
	}
}
