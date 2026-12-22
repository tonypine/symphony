package agent

import (
	"context"
	"errors"
	"sync/atomic"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/vmcheck"
)

// A new VM's report says how it stands with its checks, at once when that changes; one made before them says nothing.
func TestTheReportSaysHowANewVMStandsWithItsChecks(t *testing.T) {
	fake := &symphony{manifest: oneProject}
	a, _ := setup(t, fake, &docker{ps: `{"Service":"redis","State":"running","Health":"healthy"}`})
	a.Interval = time.Hour
	var works atomic.Bool
	a.VMChecks = &vmcheck.Checks{ConfigDir: a.ConfigDir, StateDir: a.StateDir, Logf: t.Logf, Of: []vmcheck.Check{{Failing: "A container can't be started", Run: func(context.Context) error {
		if works.Load() {
			return nil
		}
		return errors.New("no")
	}}}, Sleep: func(ctx context.Context, _ time.Duration) { vmcheck.Sleep(ctx, time.Millisecond) }}
	if a.VMChecks.Report() != nil {
		t.Fatal("no set-up, and checks")
	}
	if err := vmcheck.Mark(a.ConfigDir); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	ended := make(chan error)
	go func() { ended <- a.Run(ctx) }()
	defer func() {
		cancel()
		if err := <-ended; err != nil {
			t.Fatal(err)
		}
	}()
	await := func(want manifest.VMCheck) {
		t.Helper()
		for deadline := time.Now().Add(10 * time.Second); time.Now().Before(deadline); time.Sleep(time.Millisecond) {
			fake.mu.Lock()
			reports := fake.reports
			fake.mu.Unlock()
			if len(reports) > 0 && reports[len(reports)-1].VMCheck != nil && *reports[len(reports)-1].VMCheck == want {
				return
			}
		}
		t.Fatalf("never reported %+v", want)
	}
	await(manifest.VMCheck{State: manifest.VMCheckFailed, Failed: "A container can't be started"})
	works.Store(true)
	await(manifest.VMCheck{State: manifest.VMCheckPassed})
}
