package agent

import (
	"context"
	"errors"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// adapterSandboxes is the fake driver that also fetches UI adapters (sandbox.AdapterFetcher): it
// keeps each fetch and answers fetchFails; block makes a fetch wait until its context ends.
type adapterSandboxes struct {
	*sandboxes
	held       bool
	fetched    []string
	fetchFails error
	block      bool
	deadline   bool
}

func (d *adapterSandboxes) HasAdapter(adapter, tree string) bool { return d.held }

func (d *adapterSandboxes) FetchAdapter(ctx context.Context, adapter, tree, artifact string) error {
	d.fetched = append(d.fetched, adapter+" "+tree+" "+artifact)
	_, d.deadline = ctx.Deadline()
	if d.block {
		<-ctx.Done()
		return ctx.Err()
	}
	return d.fetchFails
}

// browserRunSpec is runSpec of a coding run on a web product: it names the web adapter's browser.
var browserRunSpec = strings.Replace(runSpec, `"limits"`, `"browser_adapter":{"name":"web-playwright","tree":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","artifact":"ghcr.io/tonypine/symphony-ui-adapter-web-playwright:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},"limits"`, 1)

func newAdapterRuns(t *testing.T) (*Runs, *adapterSandboxes) {
	t.Helper()
	runs, driver, _, _ := newRuns(t, t.TempDir())
	fetcher := &adapterSandboxes{sandboxes: driver}
	runs.Sandboxes = fetcher
	return runs, fetcher
}

func TestARunThatNamesABrowserAdapterFetchesItAfterTheImageAndBeforeTheSandbox(t *testing.T) {
	runs, driver := newAdapterRuns(t)
	if err := runs.Handle(context.Background(), start(t, "run-1", browserRunSpec)); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(driver.fetched, []string{"web-playwright bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb ghcr.io/tonypine/symphony-ui-adapter-web-playwright:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}) || !driver.deadline {
		t.Fatalf("fetched %v, bounded %v", driver.fetched, driver.deadline)
	}
	want := []string{"Download the runner done", "Get Claude Code done", "Pull the run image cached", "Get the UI adapter done", "Create the sandbox done", "Start the runner running"}
	if got := stepStates(reportedSteps(t, runs, "run-1")); !reflect.DeepEqual(got, want) {
		t.Fatalf("steps %v", got)
	}

	// The next run finds the adapter in the cache.
	driver.held, driver.state = true, sandbox.StateIdle
	if err := runs.Handle(context.Background(), start(t, "run-2", strings.Replace(browserRunSpec, `"run_id":"run-1"`, `"run_id":"run-2"`, 1))); err != nil {
		t.Fatal(err)
	}
	if got := stepStates(reportedSteps(t, runs, "run-2")); got[3] != "Get the UI adapter cached" || len(driver.fetched) != 1 {
		t.Fatalf("steps %v, fetched %v", got, driver.fetched)
	}
}

func TestAFailedBrowserAdapterFetchEndsItsStepFailedAndTheRunStillStarts(t *testing.T) {
	runs, driver := newAdapterRuns(t)
	driver.fetchFails = errors.New("ghcr.io is unreachable")
	if err := runs.Handle(context.Background(), start(t, "run-1", browserRunSpec)); err != nil {
		t.Fatal(err)
	}
	steps := reportedSteps(t, runs, "run-1")
	if got := stepStates(steps); got[3] != "Get the UI adapter failed" || got[4] != "Create the sandbox done" || got[5] != "Start the runner running" {
		t.Fatalf("steps %v", got)
	}
	if !strings.Contains(steps[3].Error, "ghcr.io is unreachable") {
		t.Fatalf("step %+v", steps[3])
	}
	if !reflect.DeepEqual(driver.calls, []string{"create formbricks-SY-1", "start formbricks-SY-1"}) {
		t.Fatalf("calls %v", driver.calls)
	}
}

func TestABrowserAdapterFetchPastItsBoundEndsItsStepFailedAndTheRunStillStarts(t *testing.T) {
	runs, driver := newAdapterRuns(t)
	driver.block = true
	runs.AdapterFetchBound = 10 * time.Millisecond
	if err := runs.Handle(context.Background(), start(t, "run-1", browserRunSpec)); err != nil {
		t.Fatal(err)
	}
	steps := reportedSteps(t, runs, "run-1")
	if got := stepStates(steps); got[3] != "Get the UI adapter failed" || got[4] != "Create the sandbox done" || got[5] != "Start the runner running" {
		t.Fatalf("steps %v", got)
	}
	if !strings.Contains(steps[3].Error, "not fetched within 10ms") {
		t.Fatalf("step %+v", steps[3])
	}
	if !reflect.DeepEqual(driver.calls, []string{"create formbricks-SY-1", "start formbricks-SY-1"}) {
		t.Fatalf("calls %v", driver.calls)
	}
}

func TestARunWithoutABrowserAdapterOrADriverThatFetchesNoneHasNoAdapterStep(t *testing.T) {
	runs, driver := newAdapterRuns(t)
	if err := runs.Handle(context.Background(), start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	if len(driver.fetched) != 0 {
		t.Fatalf("fetched %v", driver.fetched)
	}

	plain, plainDriver, _, _ := newRuns(t, t.TempDir())
	if err := plain.Handle(context.Background(), start(t, "run-1", browserRunSpec)); err != nil {
		t.Fatal(err)
	}
	for _, steps := range [][]string{stepStates(reportedSteps(t, runs, "run-1")), stepStates(reportedSteps(t, plain, "run-1"))} {
		for _, step := range steps {
			if strings.HasPrefix(step, sandbox.StepGetUIAdapter) {
				t.Fatalf("steps %v", steps)
			}
		}
	}
	if len(plainDriver.started) != 1 {
		t.Fatalf("started %v", plainDriver.started)
	}
}

func TestDefaultAdapterFetchBoundIsFiveMinutes(t *testing.T) {
	if adapterFetchBound != 5*time.Minute {
		t.Fatalf("bound %s", adapterFetchBound)
	}
}
