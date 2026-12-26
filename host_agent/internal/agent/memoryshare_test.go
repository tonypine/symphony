package agent

import (
	"context"
	"errors"
	"fmt"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// sharingDriver is a driver whose sandboxes share the host's memory (sandbox.MemoryShares): needed is what each one
// that can be read needs, held each hold it was told, sharedBy the runs each was said to share with, and ended the sandboxes whose runner is gone.
type sharingDriver struct {
	*sandboxes
	needed    map[string]int
	held      []string
	sharedBy  []int
	ended     map[string]bool
	holdFails error
}

func (d *sharingDriver) MemoryNeededMB(_ context.Context, box sandbox.Sandbox) (int, bool) {
	needed, read := d.needed[box.Key]
	return needed, read
}

func (d *sharingDriver) HoldMemory(_ context.Context, box sandbox.Sandbox, memoryMB, goingRuns int) error {
	d.sharedBy = append(d.sharedBy, goingRuns)
	d.held = append(d.held, fmt.Sprintf("%s %d", box.Key, memoryMB))
	return d.holdFails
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
	sharing := &sharingDriver{sandboxes: driver, needed: map[string]int{}, ended: map[string]bool{}}
	runs.Sandboxes = sharing
	return runs, sharing
}

func (d *sharingDriver) madeWith(t *testing.T, memoryMB ...int) {
	t.Helper()
	var made []int
	for _, spec := range d.created {
		made = append(made, spec.Limits.MemoryMB)
	}
	if !reflect.DeepEqual(made, memoryMB) {
		t.Fatalf("sandboxes made with %v MB, want %v", made, memoryMB)
	}
}

func (d *sharingDriver) heldAs(t *testing.T, held ...string) {
	t.Helper()
	if !reflect.DeepEqual(d.held, held) {
		t.Fatalf("held %q, want %q", d.held, held)
	}
}

func TestARunAloneHasTheRoomAndRunsBesideItShareItFairly(t *testing.T) {
	runs, driver := sharingRuns(t, t.TempDir())
	ctx := context.Background()
	if err := runs.Handle(ctx, start(t, "run-1", reservingSpec("run-1", "SY-1"))); err != nil {
		t.Fatal(err)
	}
	driver.madeWith(t, 8000)
	driver.heldAs(t)

	// A second run: the first, which needs little, is held to half, and the second is made with the other half.
	driver.needed["formbricks-SY-1"] = 3000
	if err := runs.Handle(ctx, start(t, "run-2", reservingSpec("run-2", "SY-2"))); err != nil {
		t.Fatal(err)
	}
	driver.madeWith(t, 8000, 4000)
	driver.heldAs(t, "formbricks-SY-1 4000")

	// A third, while the second can't be read: the second keeps its part, and the others share the rest over
	// their floors.
	if err := runs.Handle(ctx, start(t, "run-3", reservingSpec("run-3", "SY-3"))); err != nil {
		t.Fatal(err)
	}
	driver.madeWith(t, 8000, 4000, 2000)
	driver.heldAs(t, "formbricks-SY-1 4000", "formbricks-SY-1 3000")

	// The second and third end: the first has the room again, once, at the reading that finds them gone.
	driver.ended["formbricks-SY-2"], driver.ended["formbricks-SY-3"] = true, true
	later := time.Now().Add(RunnerStartGrace)
	runs.Reported(ctx, later)
	runs.Reported(ctx, later)
	driver.heldAs(t, "formbricks-SY-1 4000", "formbricks-SY-1 3000", "formbricks-SY-1 8000")
	if want := []int{2, 3, 1}; !reflect.DeepEqual(driver.sharedBy, want) {
		t.Fatalf("shared by %v, want %v", driver.sharedBy, want)
	}
	if first, third := driver.created[0].Limits.GoingRuns, driver.created[2].Limits.GoingRuns; first != 1 || third != 3 {
		t.Fatalf("made beside %d and %d runs", first, third)
	}
}

func TestARunThatUsesMostOfTheRoomKeepsItAndTheNextHasItsReserve(t *testing.T) {
	runs, driver := sharingRuns(t, t.TempDir())
	ctx := context.Background()
	if err := runs.Handle(ctx, start(t, "run-1", reservingSpec("run-1", "SY-1"))); err != nil {
		t.Fatal(err)
	}
	driver.needed["formbricks-SY-1"] = 5500
	if err := runs.Handle(ctx, start(t, "run-2", reservingSpec("run-2", "SY-2"))); err != nil {
		t.Fatal(err)
	}
	driver.madeWith(t, 8000, 2500)
	driver.heldAs(t, "formbricks-SY-1 5500")
}

func TestAHostWithNoLimitsSharesNothingAndAHoldThatFailsIsLogged(t *testing.T) {
	runs, driver := sharingRuns(t, t.TempDir())
	ctx := context.Background()
	// No reserve: the spec's memory is the run's own.
	if err := runs.Handle(ctx, start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	driver.needed["formbricks-SY-1"] = 1000
	if err := runs.Handle(ctx, start(t, "run-2", strings.Replace(strings.Replace(runSpec, "run-1", "run-2", -1), "SY-1", "SY-2", 1))); err != nil {
		t.Fatal(err)
	}
	runs.Reported(ctx, time.Now())
	driver.madeWith(t, 4096, 4096)
	driver.heldAs(t)

	runs, driver, log := sharingRunsWithLog(t, t.TempDir())
	if err := runs.Handle(ctx, start(t, "run-1", reservingSpec("run-1", "SY-1"))); err != nil {
		t.Fatal(err)
	}
	driver.needed["formbricks-SY-1"], driver.holdFails = 3000, errors.New("no such container")
	if err := runs.Handle(ctx, start(t, "run-2", reservingSpec("run-2", "SY-2"))); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(log(), "sandbox formbricks-SY-1 not held to 4000 MB of the host's memory: no such container") {
		t.Fatalf("log %q", log())
	}
}

func sharingRunsWithLog(t *testing.T, dir string) (*Runs, *sharingDriver, func() string) {
	t.Helper()
	runs, driver, _, log := newRuns(t, dir)
	sharing := &sharingDriver{sandboxes: driver, needed: map[string]int{}, ended: map[string]bool{}}
	runs.Sandboxes = sharing
	return runs, sharing, log.String
}

func TestAnAgentThatStartsAgainHoldsItsRunsToTheirPartsAtItsFirstReading(t *testing.T) {
	dir := t.TempDir()
	runs, _ := sharingRuns(t, dir)
	ctx := context.Background()
	if err := runs.Handle(ctx, start(t, "run-1", reservingSpec("run-1", "SY-1"))); err != nil {
		t.Fatal(err)
	}

	again, driver := sharingRuns(t, dir)
	driver.needed["formbricks-SY-1"] = 3000
	again.Restore(ctx)
	driver.heldAs(t)
	again.Reported(ctx, time.Now())
	driver.heldAs(t, "formbricks-SY-1 8000")
}
