package docker

import (
	"context"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

func (f fixture) isToldSlowedDown() bool {
	select {
	case <-f.driver.SlowedDown():
		return true
	case <-time.After(200 * time.Millisecond):
		return false
	}
}

func TestTheSystemTellsItSlowedTheRunsDownAndNothingUntilThen(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	two := sandbox.ShareRoom(7895, 2048, 2)
	if err := f.driver.HoldTogether(ctx, two); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("held with no control group: %v", err)
	}
	folder := f.controlGroup(t, "", 0)
	slowDown := func() {
		if err := os.WriteFile(filepath.Join(folder, "memory.events"), []byte("high 1\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	for range 2 {
		if err := f.driver.HoldTogether(ctx, two); err != nil {
			t.Fatal(err)
		}
	}
	if f.isToldSlowedDown() {
		t.Fatal("told with no change")
	}
	slowDown()
	if !f.isToldSlowedDown() {
		t.Fatal("not told of the change")
	}

	// A group made anew, and notices that can't be read any more: the next division watches again.
	if err := os.RemoveAll(folder); err != nil {
		t.Fatal(err)
	}
	f.controlGroup(t, "", 0)
	if err := f.driver.HoldTogether(ctx, two); err != nil {
		t.Fatal(err)
	}
	for f.isToldSlowedDown() {
	}
	slowDown()
	if !f.isToldSlowedDown() {
		t.Fatal("not told of a group made anew")
	}
	f.driver.memoryEventsMu.Lock()
	f.driver.memoryEvents.Close()
	f.driver.memoryEventsMu.Unlock()
	for f.isToldSlowedDown() {
	}
	if err := f.driver.HoldTogether(ctx, two); err != nil {
		t.Fatal(err)
	}
	slowDown()
	if !f.isToldSlowedDown() {
		t.Fatal("not told once watched again")
	}
}

func TestALimitThatCannotBeWrittenSaysWhichFile(t *testing.T) {
	folder := t.TempDir()
	if err := writeWaiting(filepath.Join(folder, "memory.max"), "1"); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("error %v", err)
	}
	if err := writeWaiting("/dev/full", "1"); err == nil || err.Error() != "write /dev/full: no space left on device" {
		t.Fatalf("error %v", err)
	}
}
