package vmcheck

import (
	"context"
	"errors"
	"net"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

func newChecks(t *testing.T, of ...Check) (*Checks, *[]time.Duration) {
	t.Helper()
	waits := &[]time.Duration{}
	checks := &Checks{ConfigDir: t.TempDir(), StateDir: t.TempDir(), Of: of, Logf: t.Logf}
	checks.Sleep = func(_ context.Context, wait time.Duration) { *waits = append(*waits, wait) }
	return checks, waits
}

func TestAVMMadeBeforeTheChecksIsNeverAsked(t *testing.T) {
	checks, _ := newChecks(t, Check{Failing: "never run", Run: func(context.Context) error { t.Fatal("run"); return nil }})
	checks.Run(context.Background(), func() { t.Fatal("changed") })
	if checks.Report() != nil {
		t.Fatalf("report %+v", checks.Report())
	}
}

func TestAVMTakesNoWorkUntilItsChecksPassAndSaysWhichFails(t *testing.T) {
	tries, second := 0, 0
	checks, waits := newChecks(t,
		Check{Failing: "A click does not reach a window", Run: func(context.Context) error {
			if tries++; tries < 5 {
				return errors.New("boom")
			}
			return nil
		}},
		Check{Failing: "second", Run: func(context.Context) error { second++; return nil }})
	if err := Mark(checks.ConfigDir); err != nil {
		t.Fatal(err)
	}
	if report := checks.Report(); report == nil || report.State != manifest.VMCheckRunning {
		t.Fatalf("report %+v", report)
	}
	var said []manifest.VMCheck
	checks.Run(context.Background(), func() { said = append(said, *checks.Report()) })
	want := []manifest.VMCheck{{State: manifest.VMCheckFailed, Failed: "A click does not reach a window"}, {State: manifest.VMCheckPassed}}
	if len(said) != 2 || said[0] != want[0] || said[1] != want[1] {
		t.Fatalf("said %+v", said)
	}
	if len(*waits) != 4 || (*waits)[1] != soonAgain || (*waits)[2] != again || second != 1 {
		t.Fatalf("waits %v, second run %d times", *waits, second)
	}
	// Passed once, never asked again: an agent that starts anew has the same answer.
	after := &Checks{ConfigDir: checks.ConfigDir, StateDir: checks.StateDir, Of: checks.Of}
	after.Run(context.Background(), func() { t.Fatal("changed") })
	if report := after.Report(); report.State != manifest.VMCheckPassed || tries != 5 {
		t.Fatalf("report %+v after %d tries", report, tries)
	}
}

func TestChecksThatCantBeKeptDidNotPass(t *testing.T) {
	checks, _ := newChecks(t)
	checks.StateDir += "/missing"
	if err := Mark(checks.ConfigDir); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	checks.Run(ctx, cancel)
	if report := checks.Report(); report.State != manifest.VMCheckFailed {
		t.Fatalf("report %+v", report)
	}
}

func TestThePortCheck(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	check := portClosed(listener.Addr().String())
	if check.Run(context.Background()) == nil {
		t.Fatal("an open port passes")
	}
	listener.Close()
	if err := check.Run(context.Background()); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if check.Run(ctx) == nil {
		t.Fatal("a check cut short passes")
	}
	Sleep(ctx, time.Hour)
}
