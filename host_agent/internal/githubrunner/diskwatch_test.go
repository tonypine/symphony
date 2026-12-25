package githubrunner

import (
	"context"
	"errors"
	"maps"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// writingMachine is a Machine whose jobs wrote written outside their disks.
type writingMachine struct {
	*fakeMachine
	written map[string]int64
	err     error
	// notes counts the reads of how full the jobs' own disks are.
	notes atomic.Int64
}

func (m *writingMachine) NoteDiskUse() { m.notes.Add(1) }

func (m *writingMachine) WrittenBytes(context.Context) (map[string]int64, error) {
	return maps.Clone(m.written), m.err
}

func gigabytes(written map[string]int64) map[string]int64 {
	for id := range written {
		written[id] <<= 30
	}
	return written
}

// watched is a disk watch over three running jobs, and what the runners log.
func watched(t *testing.T) (*diskWatch, *writingMachine, *strings.Builder) {
	t.Helper()
	runners, fake := newRunners()
	for _, id := range []string{"rnr_1", "rnr_2", "rnr_3"} {
		fake.runners[id] = Found{ID: id, Running: true}
	}
	machine := &writingMachine{fakeMachine: fake}
	runners.Machine = machine
	logs := &strings.Builder{}
	runners.Log.SetOutput(logs)
	return &diskWatch{runners: runners, machine: machine}, machine, logs
}

// The job ended is the one that wrote most since the VM last had room, not the one that holds most: on an 80 GB disk, once
// less than 10 GB are free.
func TestTheJobThatFillsTheVMsDiskIsEnded(t *testing.T) {
	watch, machine, _ := watched(t)
	ctx := context.Background()
	machine.written = gigabytes(map[string]int64{"rnr_1": 25, "rnr_2": 1})
	watch.look(ctx, 80, 40)
	// A job that came since, and one that goes on writing while there is room.
	machine.written = gigabytes(map[string]int64{"rnr_1": 26, "rnr_2": 33, "rnr_3": 4})
	watch.look(ctx, 80, 10)
	if len(machine.runners) != 3 {
		t.Fatalf("ended with room: %v", machine.runners)
	}
	watch.look(ctx, 80, 6.4)
	if _, left := machine.runners["rnr_2"]; left || len(machine.runners) != 2 {
		t.Fatalf("runners %v", machine.runners)
	}
	want := manifest.GitHubRunner{ID: "rnr_2", State: manifest.GitHubRunnerEnded, TookJob: true, Broke: true,
		Why: "The VM was almost out of disk, with 6.4 GB free, and the job wrote 32.0 GB to its work folder, /tmp or its system."}
	for _, runner := range watch.runners.Reported(ctx) {
		if runner.ID == "rnr_2" && !reflect.DeepEqual(runner, want) {
			t.Fatalf("%+v", runner)
		}
	}
	// Still short of room: the next one that wrote goes.
	delete(machine.written, "rnr_2")
	watch.look(ctx, 80, 7)
	if _, left := machine.runners["rnr_3"]; left || len(machine.runners) != 1 {
		t.Fatalf("runners %v", machine.runners)
	}
	// What is left wrote little since: it is not what fills the disk.
	delete(machine.written, "rnr_3")
	machine.written["rnr_1"] = 25<<30 + 900<<20
	watch.look(ctx, 80, 7)
	if len(machine.runners) != 1 {
		t.Fatalf("runners %v", machine.runners)
	}
}

// What fills the disk may be a ticket's: no job is ended for it, and the log says so once until there is room again.
func TestNoJobIsEndedForADiskItDoesNotFill(t *testing.T) {
	watch, machine, logs := watched(t)
	ctx := context.Background()
	const none = "the VM is almost out of disk, with 5.0 GB free, and no GitHub job is ended: none wrote 1 GB outside its disks since there was room"
	machine.written = gigabytes(map[string]int64{"rnr_1": 25})
	watch.look(ctx, 80, 40)
	for range 3 {
		watch.look(ctx, 80, 5)
	}
	if len(machine.runners) != 3 || strings.Count(logs.String(), none) != 1 {
		t.Fatalf("runners %v, logs %s", machine.runners, logs)
	}
	watch.look(ctx, 80, 40)
	watch.look(ctx, 80, 5)
	if strings.Count(logs.String(), none) != 2 {
		t.Fatalf("logs %s", logs)
	}

	// What can't be read ends nothing, and is said.
	machine.err = errors.New("no docker")
	watch.look(ctx, 80, 5)
	for range 3 {
		watch.look(ctx, 0, 0)
	}
	if len(machine.runners) != 3 || !strings.Contains(logs.String(), "could not be read: no docker") ||
		strings.Count(logs.String(), "no GitHub job is ended for disk: the VM's could not be read") != 1 {
		t.Fatalf("runners %v, logs %s", machine.runners, logs)
	}

	machine.err, machine.removes, machine.written["rnr_2"] = nil, errors.New("it stays"), 3<<30
	watch.look(ctx, 80, 5)
	if !strings.Contains(logs.String(), "could not be ended: it stays") {
		t.Fatalf("logs %s", logs)
	}
}

// While there is room, what the jobs wrote is measured once a minute: it walks their files.
func TestTheJobsFilesAreMeasuredOnceAMinuteWhileThereIsRoom(t *testing.T) {
	watch, machine, _ := watched(t)
	ctx := context.Background()
	machine.written = gigabytes(map[string]int64{"rnr_1": 2})
	watch.look(ctx, 80, 40)
	machine.written = gigabytes(map[string]int64{"rnr_1": 9})
	watch.look(ctx, 80, 40)
	if watch.before["rnr_1"] != 2<<30 {
		t.Fatalf("measured again at once: %v", watch.before)
	}
	watch.measuredAt = time.Now().Add(-2 * measureEvery)
	watch.look(ctx, 80, 40)
	if watch.before["rnr_1"] != 9<<30 {
		t.Fatalf("not measured again: %v", watch.before)
	}
}

func TestTheDiskIsWatchedUntilTheAgentEnds(t *testing.T) {
	before := diskLookEvery
	diskLookEvery = time.Millisecond
	defer func() { diskLookEvery = before }()
	watch, machine, _ := watched(t)
	machine.written = gigabytes(map[string]int64{"rnr_1": 30})
	ended := make(chan struct{}, 10)
	watch.runners.Changed = func() { ended <- struct{}{} }
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		watch.runners.WatchDisk(ctx, func() (float64, float64) { return 80, 2 })
		close(done)
	}()
	<-ended
	cancel()
	<-done
	if _, left := machine.runners["rnr_1"]; left {
		t.Fatal("it still runs")
	}
	if machine.notes.Load() == 0 {
		t.Fatal("how full the jobs' own disks are was not read")
	}
	// A Machine that can't say what its jobs wrote is not watched.
	watch.runners.Machine = machine.fakeMachine
	watch.runners.WatchDisk(context.Background(), nil)
}
