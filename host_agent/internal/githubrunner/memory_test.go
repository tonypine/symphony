package githubrunner

import (
	"context"
	"errors"
	"strings"
	"sync"
	"testing"
	"time"
)

type meteredMachine struct {
	*fakeMachine
	used map[string]int
	err  error
}

func (m meteredMachine) UsedMB(context.Context) (map[string]int, error) { return m.used, m.err }

func TestAJobOverItsPlaceIsEndedOnlyWhenTheVMRunsOutOfMemory(t *testing.T) {
	before := lookEvery
	lookEvery = time.Millisecond
	defer func() { lookEvery = before }()
	runners, machine := newRunners()
	for _, id := range []string{"rnr_1", "rnr_2", "rnr_3"} {
		machine.runners[id] = Found{ID: id, Running: true}
	}
	runners.Machine = meteredMachine{fakeMachine: machine, used: map[string]int{"rnr_1": 5000, "rnr_2": 9000, "rnr_3": 4000}}
	changed := make(chan struct{}, 10)
	runners.Changed = func() { changed <- struct{}{} }

	var mu sync.Mutex
	available, looks := 8000, 0
	free := func() (int, int) {
		mu.Lock()
		defer mu.Unlock()
		looks++
		// Low now and then is no lack of memory.
		if available == 8000 && looks%3 != 0 {
			return 500, 1024
		}
		return available, 1024
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { runners.WatchMemory(ctx, free); close(done) }()
	time.Sleep(50 * time.Millisecond)
	if len(changed) != 0 {
		t.Fatal("a job was ended while the VM had memory")
	}

	mu.Lock()
	available = 700
	mu.Unlock()
	<-changed
	mu.Lock()
	available = 8001
	mu.Unlock()
	reported := map[string]string{}
	for _, runner := range runners.Reported(ctx) {
		reported[runner.ID] = runner.State
		if runner.ID == "rnr_2" && (!runner.Broke || runner.Why != "The VM was out of memory, with 700 MB free, and the job used 9000 MB, above the 4096 MB of its place.") {
			t.Fatalf("%+v", runner)
		}
	}
	if len(reported) != 3 || reported["rnr_1"] != "running" || reported["rnr_2"] != "ended" || reported["rnr_3"] != "running" {
		t.Fatalf("reported %v", reported)
	}
	if _, left := machine.runners["rnr_2"]; left {
		t.Fatal("it still runs")
	}
	cancel()
	<-done
}

func TestNoJobIsEndedForMemoryThatIsNotItsToGive(t *testing.T) {
	runners, machine := newRunners()
	var logs strings.Builder
	runners.Log.SetOutput(&logs)
	machine.runners["rnr_1"] = Found{ID: "rnr_1", Running: true}
	ctx := context.Background()
	runners.endLargest(ctx, meteredMachine{used: map[string]int{"rnr_1": 4096}}, 100)
	runners.endLargest(ctx, meteredMachine{err: errors.New("top: no")}, 100)
	runners.MemoryMB = func() int { return 0 }
	runners.endLargest(ctx, meteredMachine{used: map[string]int{"rnr_1": 90000}}, 100)
	if len(machine.runners) != 1 || !strings.Contains(logs.String(), "top: no") ||
		!strings.Contains(logs.String(), "the VM is out of memory, with 100 MB free, and no GitHub job is ended: Symphony set no memory for a place") {
		t.Fatalf("runners %v, logs %s", machine.runners, logs.String())
	}
	// A machine whose containers have a limit of their own is not watched.
	runners.WatchMemory(ctx, nil)

	runners.MemoryMB, machine.removes = func() int { return 1 }, errors.New("it stays")
	runners.endLargest(ctx, meteredMachine{used: map[string]int{"rnr_1": 2}}, 100)
	if !strings.Contains(logs.String(), "could not be ended: it stays") {
		t.Fatalf("logs %s", logs.String())
	}
}

// With no limits from Symphony there is no floor to watch the VM's memory by: the watch says so, once.
func TestAWatchWithNoLimitsSaysItEndsNoJob(t *testing.T) {
	before := lookEvery
	lookEvery = time.Millisecond
	defer func() { lookEvery = before }()
	runners, machine := newRunners()
	var logs strings.Builder
	var logged sync.Mutex
	runners.Log.SetOutput(writerFunc(func(text []byte) (int, error) {
		logged.Lock()
		defer logged.Unlock()
		return logs.Write(text)
	}))
	runners.Machine = meteredMachine{fakeMachine: machine}
	looks := make(chan struct{}, 100)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		runners.WatchMemory(ctx, func() (int, int) {
			select {
			case looks <- struct{}{}:
			default:
			}
			return 500, 0
		})
		close(done)
	}()
	for range 5 {
		<-looks
	}
	cancel()
	<-done
	logged.Lock()
	defer logged.Unlock()
	if strings.Count(logs.String(), "no GitHub job is ended for memory: Symphony set no memory to keep free on the VM") != 1 {
		t.Fatalf("logs %q", logs.String())
	}
}

type writerFunc func([]byte) (int, error)

func (w writerFunc) Write(text []byte) (int, error) { return w(text) }
