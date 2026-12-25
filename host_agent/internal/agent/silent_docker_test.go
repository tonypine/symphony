package agent

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// silentSandboxes are sandboxes whose Docker answers nothing while silent is set.
type silentSandboxes struct {
	*sandboxes
	silent atomic.Bool
}

func (s *silentSandboxes) Health(ctx context.Context, box sandbox.Sandbox) (sandbox.State, error) {
	if s.silent.Load() {
		<-ctx.Done()
		return "", ctx.Err()
	}
	return s.sandboxes.Health(ctx, box)
}

// holdRun has a's disk hold a sandbox with a run whose runner started long ago.
func holdRun(t *testing.T, a *Agent) {
	t.Helper()
	dir := filepath.Join(a.StateDir, "runs")
	for _, folder := range []string{"tickets", "started"} {
		if err := os.MkdirAll(filepath.Join(dir, folder), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	started := filepath.Join(dir, "started", "run-1")
	for path, text := range map[string]string{filepath.Join(dir, "tickets", "web-issue-1"): "run-1", started: ""} {
		if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	old := time.Now().Add(-RunnerStartGrace - time.Hour)
	if err := os.Chtimes(started, old, old); err != nil {
		t.Fatal(err)
	}
}

func TestAHostReportsWhileItsDockerDoesNotAnswerAndSaysWhatItWaitsOn(t *testing.T) {
	fake := &symphony{manifest: `{"id":"hmf_1","projects":[]}`}
	a, _ := setup(t, fake, &docker{})
	driver := &silentSandboxes{sandboxes: &sandboxes{}}
	a.Sandboxes, a.HostKind, a.AnswerTimeout = driver, "linux", 500*time.Millisecond
	holdRun(t, a)
	end := runUntilEnd(t, a)
	isWhole := func(report manifest.Report) bool {
		return report.Error == "" && report.Status == manifest.StatusLive && len(report.Runs) == 1 && len(report.Capacity.RunImages) == 1
	}
	eventually(t, "the host reported whole", func() bool {
		reports := fake.taken()
		return len(reports) > 0 && isWhole(reports[len(reports)-1])
	})

	driver.silent.Store(true)
	before := len(fake.taken())
	said := func(what string, hasRuns bool) func() bool {
		return func() bool {
			for _, report := range fake.taken()[before:] {
				// Its sandboxes are listed in every report: one left out would be taken for gone.
				if len(report.Capacity.Sandboxes) != 1 {
					t.Fatalf("report = %+v", report)
				}
				if strings.Contains(report.Error, what) && (report.Runs != nil) == hasRuns {
					return true
				}
			}
			return false
		}
	}
	eventually(t, "a report beside the one that waits", said("for Docker's list of runs", false))
	eventually(t, "a report that went on without the answer", said("no answer in 500ms for Docker's list of runs", true))
	for _, report := range fake.taken()[before:] {
		for _, run := range report.Runs {
			if run.RunnerGone {
				t.Fatalf("a run nobody could ask about is said gone: %+v", report)
			}
		}
	}

	driver.silent.Store(false)
	eventually(t, "the host reported whole again", func() bool {
		reports := fake.taken()
		return isWhole(reports[len(reports)-1])
	})
	end()
}

// A pass that waits on Docker for how the services are ends its wait, and says what it had no answer to.
func TestAPassNamesTheServicesDockerDidNotSay(t *testing.T) {
	fake := &symphony{manifest: oneProject}
	d := &docker{ps: `{"Service":"redis","State":"running","Health":"healthy"}`}
	a, _ := setup(t, fake, d)
	a.AnswerTimeout = 50 * time.Millisecond
	a.Docker = func(ctx context.Context, dir string, args ...string) ([]byte, error) {
		if strings.Contains(strings.Join(args, " "), " ps --all") {
			<-ctx.Done()
			return nil, ctx.Err()
		}
		return d.run(ctx, dir, args...)
	}
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	a.Pass(context.Background())
	reports := fake.taken()
	last := reports[len(reports)-1]
	if last.Status != manifest.StatusFailed || !strings.Contains(last.Error, "no answer in 50ms for Docker's list of services") {
		t.Fatalf("report = %+v", last)
	}
}
