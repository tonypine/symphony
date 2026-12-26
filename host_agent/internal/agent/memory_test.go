package agent

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"reflect"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// sharingDriver is a driver whose sandboxes share the host's memory (sandbox.SharedMemory): given is what each was told it works by, together how the runs were held, used what each uses,
// stops the sandboxes it was told to stop, and ended the sandboxes whose runner is gone.
type sharingDriver struct {
	*sandboxes
	given     []string
	together  []string
	ended     map[string]bool
	giveFails error
	holdFails error
	own       map[string]bool
	ownFails  error
	slowed    chan struct{}

	mu        sync.Mutex
	used      map[string]int
	usedFails error
	stops     []string
	stopFails error
	goesOn    bool
	looks     int
}

func (d *sharingDriver) HasOwnMemory(_ context.Context, box sandbox.Sandbox, _ *sandbox.Spec) (bool, error) {
	return d.own[box.Key], d.ownFails
}

func (d *sharingDriver) SlowedDown() <-chan struct{} { return d.slowed }

func (d *sharingDriver) GiveMemory(_ context.Context, box sandbox.Sandbox, memory sandbox.RunMemory) error {
	d.given = append(d.given, fmt.Sprintf("%s %d of %d beside %d", box.Key, memory.GuaranteedMB, memory.MostMB, memory.GoingRuns-1))
	return d.giveFails
}

func (d *sharingDriver) HoldTogether(_ context.Context, memory sandbox.RunsMemory) error {
	d.together = append(d.together, fmt.Sprintf("%d runs in %d, slowed at %d", memory.GoingRuns, memory.RoomMB, memory.BrakeMB()))
	return d.holdFails
}

func (d *sharingDriver) UsedTogetherMB() (int, bool) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.looks++
	together := 0
	for _, usedMB := range d.used {
		together += usedMB
	}
	return together, d.used != nil
}

func (d *sharingDriver) UsedByRunMB(context.Context) (map[string]int, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	return maps.Clone(d.used), d.usedFails
}

// StopForMemory leaves the sandbox what is guaranteed to it, as one that ended or gave the rest back does.
func (d *sharingDriver) StopForMemory(_ context.Context, box sandbox.Sandbox, usedMB int) (bool, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.stops = append(d.stops, fmt.Sprintf("%s at %d", box.Key, usedMB))
	d.used[box.Key] = 0
	return d.stopFails == nil && !d.goesOn, d.stopFails
}

func (d *sharingDriver) Health(_ context.Context, box sandbox.Sandbox) (sandbox.State, error) {
	if d.ended[box.Key] {
		return sandbox.StateIdle, nil
	}
	return sandbox.StateRunning, nil
}

// reservingSpec is runSpec for run and ticket of a host Symphony set limits on: 8000 MB for its sandboxes, 2000 MB
// reserved for each run.
func reservingSpec(run, ticket string) string {
	spec := strings.Replace(runSpec, `"limits":{"cpus":2,"memory_mb":4096}`, `"limits":{"cpus":6,"memory_mb":8000,"memory_reservation_mb":2000}`, 1)
	return strings.Replace(strings.Replace(spec, "run-1", run, -1), "SY-1", ticket, 1)
}

func sharingRuns(t *testing.T, dir string) (*Runs, *sharingDriver) {
	t.Helper()
	runs, driver, _, _ := newRuns(t, dir)
	sharing := &sharingDriver{sandboxes: driver, ended: map[string]bool{}, slowed: make(chan struct{})}
	runs.Sandboxes = sharing
	return runs, sharing
}

func (d *sharingDriver) madeWith(t *testing.T, want ...string) {
	t.Helper()
	var made []string
	for _, spec := range d.created {
		made = append(made, fmt.Sprintf("%d of %d beside %d", spec.Limits.MemoryReservationMB, spec.Limits.MemoryMB, spec.Limits.GoingRuns-1))
	}
	if !reflect.DeepEqual(made, want) {
		t.Fatalf("sandboxes made with %q, want %q", made, want)
	}
}

func (d *sharingDriver) gave(t *testing.T, want ...string) {
	t.Helper()
	if !reflect.DeepEqual(d.given, want) {
		t.Fatalf("given %q, want %q", d.given, want)
	}
	d.given = nil
}

func startReserving(t *testing.T, runs *Runs, run, ticket string) {
	t.Helper()
	if err := runs.Handle(context.Background(), start(t, run, reservingSpec(run, ticket))); err != nil {
		t.Fatal(err)
	}
}

func TestEachRunMayUseTheRoomAndIsGuaranteedItsReserveAsRunsComeAndGo(t *testing.T) {
	runs, driver := sharingRuns(t, t.TempDir())
	ctx := context.Background()
	startReserving(t, runs, "run-1", "SY-1")
	driver.gave(t)
	startReserving(t, runs, "run-2", "SY-2")
	driver.gave(t, "formbricks-SY-1 2000 of 8000 beside 1")

	// A sandbox that could not be given its own as the third arrives is given it at the next reading of the runs.
	driver.giveFails = errors.New("no such container")
	startReserving(t, runs, "run-3", "SY-3")
	driver.madeWith(t, "2000 of 8000 beside 0", "2000 of 8000 beside 1", "2000 of 8000 beside 2")
	driver.gave(t, "formbricks-SY-1 2000 of 8000 beside 2", "formbricks-SY-2 2000 of 8000 beside 2")
	driver.giveFails = nil
	later := time.Now().Add(RunnerStartGrace)
	runs.Reported(ctx, later)
	driver.gave(t, "formbricks-SY-1 2000 of 8000 beside 2", "formbricks-SY-2 2000 of 8000 beside 2", "formbricks-SY-3 2000 of 8000 beside 2")

	// The second and third end: the first is alone again, told once, at the reading that finds them gone.
	driver.ended["formbricks-SY-2"], driver.ended["formbricks-SY-3"] = true, true
	runs.Reported(ctx, later)
	runs.Reported(ctx, later)
	driver.gave(t, "formbricks-SY-1 2000 of 8000 beside 0")
	want := []string{"1 runs in 8000, slowed at 0", "2 runs in 8000, slowed at 7744", "3 runs in 8000, slowed at 7744", "3 runs in 8000, slowed at 7744", "1 runs in 8000, slowed at 0"}
	if !reflect.DeepEqual(driver.together, want) {
		t.Fatalf("held together %q, want %q", driver.together, want)
	}
}

func TestAHostWithNoLimitsSharesNothingAndWhatFailsIsLogged(t *testing.T) {
	runs, driver := sharingRuns(t, t.TempDir())
	ctx := context.Background()
	// No reserve: the spec's memory is the run's own.
	if err := runs.Handle(ctx, start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	runs.Reported(ctx, time.Now())
	if driver.created[0].Limits.MemoryMB != 4096 || len(driver.together) != 0 {
		t.Fatalf("made with %+v, held together %q", driver.created[0].Limits, driver.together)
	}
	driver.gave(t)

	runs, driver, log := sharingRunsWithLog(t, t.TempDir())
	driver.holdFails = errors.New("no systemd")
	startReserving(t, runs, "run-1", "SY-1")
	driver.giveFails = errors.New("no such container")
	startReserving(t, runs, "run-2", "SY-2")
	for _, want := range []string{"the runs are not held together to 8000 MB of the host's memory: no systemd", "sandbox formbricks-SY-1 not guaranteed 2000 MB of the host's memory yet: no such container"} {
		if !strings.Contains(log(), want) {
			t.Fatalf("log %q lacks %q", log(), want)
		}
	}
}

func sharingRunsWithLog(t *testing.T, dir string) (*Runs, *sharingDriver, func() string) {
	t.Helper()
	runs, driver, _, log := newRuns(t, dir)
	sharing := &sharingDriver{sandboxes: driver, ended: map[string]bool{}, slowed: make(chan struct{})}
	runs.Sandboxes = sharing
	return runs, sharing, log.String
}

func TestAnAgentThatStartsAgainDividesTheMemoryAtItsFirstReading(t *testing.T) {
	dir := t.TempDir()
	runs, _ := sharingRuns(t, dir)
	ctx := context.Background()
	startReserving(t, runs, "run-1", "SY-1")

	again, driver := sharingRuns(t, dir)
	again.Restore(ctx)
	driver.gave(t)
	again.Reported(ctx, time.Now())
	driver.gave(t, "formbricks-SY-1 2000 of 8000 beside 0")
}

// watchedRuns are tickets' runs going on a host of 8000 MB for them, 2000 MB guaranteed to each, whose memory is watched
// until the test ends.
func watchedRuns(t *testing.T, tickets ...string) (*Runs, *sharingDriver, func() string) {
	t.Helper()
	pause := memoryLookPause
	memoryLookPause = time.Millisecond
	runs, driver, log := sharingRunsWithLog(t, t.TempDir())
	for index, ticket := range tickets {
		startReserving(t, runs, fmt.Sprintf("run-%d", index+1), ticket)
	}
	ctx, cancel := context.WithCancel(context.Background())
	over := make(chan struct{})
	go func() { runs.WatchMemory(ctx); close(over) }()
	t.Cleanup(func() { cancel(); <-over; memoryLookPause = pause })
	return runs, driver, log
}

// use has the runs use used, which slows them down, and answers the sandboxes stopped a while later.
func (d *sharingDriver) use(used map[string]int) []string {
	d.mu.Lock()
	d.used, d.stops = used, nil
	d.mu.Unlock()
	d.slowed <- struct{}{}
	time.Sleep(50 * time.Millisecond)
	d.mu.Lock()
	defer d.mu.Unlock()
	return slices.Clone(d.stops)
}

func TestTheRunFurthestAboveItsGuaranteeIsStoppedOnceTheRunsLeftNoMemory(t *testing.T) {
	_, driver, _ := watchedRuns(t, "SY-1", "SY-2", "SY-3")
	cases := []struct {
		name string
		used map[string]int
		want []string
	}{
		{"nothing read", nil, nil},
		{"room left", map[string]int{"formbricks-SY-1": 4000, "formbricks-SY-2": 2000, "formbricks-SY-3": 1600}, nil},
		{"one above, two inside", map[string]int{"formbricks-SY-1": 1900, "formbricks-SY-2": 3900, "formbricks-SY-3": 1900}, []string{"formbricks-SY-2 at 3900"}},
		{"two above", map[string]int{"formbricks-SY-1": 2600, "formbricks-SY-2": 1700, "formbricks-SY-3": 3400}, []string{"formbricks-SY-3 at 3400"}},
		{"a sandbox with no run going", map[string]int{"formbricks-SY-1": 1900, "formbricks-SY-2": 1700, "formbricks-SY-9": 4100}, nil},
	}
	for _, c := range cases {
		if stops := driver.use(c.used); !reflect.DeepEqual(stops, c.want) {
			t.Errorf("%s: stopped %q, want %q", c.name, stops, c.want)
		}
	}
}

func TestTheAgentReadsNothingUntilTheRunsAreSlowedDown(t *testing.T) {
	_, driver, _ := watchedRuns(t, "SY-1", "SY-2")
	driver.mu.Lock()
	driver.used = map[string]int{"formbricks-SY-1": 5900, "formbricks-SY-2": 1900}
	driver.mu.Unlock()
	time.Sleep(50 * time.Millisecond)
	driver.mu.Lock()
	defer driver.mu.Unlock()
	if driver.looks != 0 || len(driver.stops) != 0 {
		t.Fatalf("%d looks, stopped %q", driver.looks, driver.stops)
	}
}

// SY-1's sandbox was made before the group: an even part of the room is its own, and the others share the rest.
func TestASandboxOutsideTheGroupHasAPartOfItsOwnAndTheOthersShareTheRest(t *testing.T) {
	runs, driver, log := sharingRunsWithLog(t, t.TempDir())
	driver.own = map[string]bool{"formbricks-SY-1": true}
	startReserving(t, runs, "run-1", "SY-1")
	if runs.shared.Load() != nil || len(driver.together) != 0 {
		t.Fatalf("held together %q", driver.together)
	}
	startReserving(t, runs, "run-2", "SY-2")
	startReserving(t, runs, "run-3", "SY-3")
	driver.madeWith(t, "8000 of 8000 beside 0", "2000 of 4000 beside 0", "2000 of 5334 beside 1")
	driver.gave(t, "formbricks-SY-1 4000 of 4000 beside 0", "formbricks-SY-1 2666 of 2666 beside 0", "formbricks-SY-2 2000 of 5334 beside 1")
	if want := []string{"1 runs in 4000, slowed at 0", "2 runs in 5334, slowed at 5078"}; !reflect.DeepEqual(driver.together, want) {
		t.Fatalf("held together %q, want %q", driver.together, want)
	}

	// One that can't be read is divided for again at the next reading.
	driver.ownFails = errors.New("no Docker")
	runs.divideMemory(context.Background(), nil)
	if want := "whether sandbox formbricks-SY-1 shares the host's memory could not be read: no Docker"; runs.division.among != nil || !strings.Contains(log(), want) {
		t.Fatalf("divided for %q, log %q", runs.division.among, log())
	}
}

func TestARunAloneIsNeverStoppedByTheWatch(t *testing.T) {
	_, driver, _ := watchedRuns(t, "SY-1")
	if stops := driver.use(map[string]int{"formbricks-SY-1": 8000}); len(stops) != 0 {
		t.Fatalf("stopped %q", stops)
	}
}

func TestAStopForMemoryIsReportedAndLoggedAndOneThatFailsIsLogged(t *testing.T) {
	runs, driver, log := sharingRunsWithLog(t, t.TempDir())
	startReserving(t, runs, "run-1", "SY-1")
	startReserving(t, runs, "run-2", "SY-2")
	reports := 0
	runs.Changed = func() { reports++ }
	shared := *runs.shared.Load()
	stop := func() {
		driver.used = map[string]int{"formbricks-SY-1": 5800, "formbricks-SY-2": 1900}
		runs.stopFurthestAbove(context.Background(), driver, shared)
	}
	stop()
	if want := "sandbox formbricks-SY-1 was stopped, which used 5800 MB, above the 2000 MB guaranteed to it"; reports != 1 || !strings.Contains(log(), want) {
		t.Fatalf("%d reports, log %q", reports, log())
	}
	driver.goesOn = true
	stop()
	driver.stopFails = errors.New("no such control group")
	stop()
	driver.usedFails = errors.New("no Docker")
	stop()
	for _, want := range []string{"sandbox formbricks-SY-1, which uses 5800 MB, could not be stopped: no such control group", "what each uses could not be read: no Docker"} {
		if !strings.Contains(log(), want) {
			t.Errorf("log %q lacks %q", log(), want)
		}
	}
	if reports != 1 {
		t.Fatalf("%d reports", reports)
	}
}
