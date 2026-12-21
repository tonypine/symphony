//go:build !windows

package macuser

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/desktop"
)

// TakeControl holds the desktop for one person at a time, starts the input helper as the desktop user, and tells
// why when the helper stops on its own; a VM made before the helper says it needs a recreate.
func TestTakeControlHoldsTheDesktopForOnePersonAndTellsWhyItsHelperStopped(t *testing.T) {
	f := newFixture(t)
	f.driver.ProvisioningPaths.SymphonyFolder = t.TempDir()
	watched := f.driver.WatchedDesktop()
	if _, err := watched.TakeControl(context.Background()); err == nil || !strings.Contains(err.Error(), "needs a recreate") {
		t.Fatalf("a VM with no input helper: %v", err)
	}
	program := f.driver.inputHelperProgram()
	if err := os.MkdirAll(filepath.Dir(program), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(program, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	changed, stop := watched.Watch()
	defer stop()
	hands, err := watched.TakeControl(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	<-changed
	if _, err := watched.TakeControl(context.Background()); !errors.Is(err, desktop.ErrPersonHolds) {
		t.Fatalf("a second person took the desktop: %v", err)
	}
	// The fake launchctl ends at once, having said nothing.
	select {
	case why := <-hands.Stopped():
		if why.Error() != "the input helper stopped" {
			t.Fatalf("why: %v", why)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the helper's end was not told")
	}
	hands.Release()
	hands.Release()
	if !strings.Contains(strings.Join(f.argv(t), "\n"), "launchctl asuser 502 /opt/symphony/symphony-agent as-user 502 20 -- "+program) {
		t.Fatalf("the helper did not start as the desktop user: %s", strings.Join(f.argv(t), "\n"))
	}
	again, err := watched.TakeControl(context.Background())
	if err != nil {
		t.Fatalf("given back, the desktop is not taken again: %v", err)
	}
	again.Release()
	if watched.RunWaiting() {
		t.Fatal("a run waits with none asking")
	}
}

func TestTheInputHelpersEndSaysWhatItSaid(t *testing.T) {
	for _, tc := range []struct {
		waited error
		said   string
		want   string
	}{
		{nil, "  not trusted for Accessibility\n", "the input helper stopped: not trusted for Accessibility"},
		{errors.New("exit status 1"), "", "the input helper stopped: exit status 1"},
		{nil, "", "the input helper stopped"},
	} {
		if got := helperStopped(tc.waited, tc.said).Error(); got != tc.want {
			t.Fatalf("%q", got)
		}
	}
}

// The helper's process group is killed after the grace only while the helper still runs: once it was waited for,
// its group number may be another program's.
func TestReleaseKillsTheHelpersGroupOnlyWhileTheHelperRuns(t *testing.T) {
	for _, exited := range []bool{true, false} {
		killed := make(chan struct{}, 1)
		hands := &inputHands{stdin: nopWriteCloser{}, release: func() {}, exited: make(chan struct{}), grace: time.Millisecond, kill: func() { killed <- struct{}{} }}
		if exited {
			close(hands.exited)
		}
		hands.Release()
		select {
		case <-killed:
			if exited {
				t.Fatal("the group of a helper that had ended was killed")
			}
		case <-time.After(200 * time.Millisecond):
			if !exited {
				t.Fatal("a helper still running was not killed")
			}
		}
	}
}

type nopWriteCloser struct{}

func (nopWriteCloser) Write(data []byte) (int, error) { return len(data), nil }
func (nopWriteCloser) Close() error                   { return nil }
