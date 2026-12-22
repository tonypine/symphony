//go:build !windows

package desktop

import (
	"context"
	"errors"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// whose names the turns a lock reports: "sy-1 | rnr_1, sy-2".
func whose(lock *Lock) string {
	turns := lock.Turns()
	holder := "no one"
	if turns.Holder != nil {
		holder = turns.Holder.Sandbox + turns.Holder.RunnerID
	}
	var waiting []string
	for _, turn := range turns.Waiting {
		waiting = append(waiting, turn.Sandbox+turn.RunnerID)
	}
	return holder + " | " + strings.Join(waiting, ", ")
}

func awaitWhose(t *testing.T, lock *Lock, want string) {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); whose(lock) != want; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("turns %q, not %q", whose(lock), want)
		}
	}
}

func TestTheDesktopGoesInTheOrderItWasAskedForAndOneThatLeavesTheLineHoldsNobodyUp(t *testing.T) {
	changed := make(chan struct{}, 100)
	lock := &Lock{Path: filepath.Join(t.TempDir(), "desktop.lock"), TurnsChanged: func() { changed <- struct{}{} }}
	release, err := lock.Take(context.Background(), manifest.DesktopTurn{Kind: manifest.DesktopTurnQA, Sandbox: "sy-1"})
	if err != nil {
		t.Fatal(err)
	}
	if len(changed) != 1 {
		t.Fatalf("told %d times of a turn that came at once", len(changed))
	}

	type taken struct {
		release func()
		err     error
	}
	took := map[string]chan taken{}
	ctx, leaves := context.WithCancel(context.Background())
	line := "sy-1 | "
	for _, next := range []struct {
		ctx  context.Context
		turn manifest.DesktopTurn
	}{
		{context.Background(), manifest.DesktopTurn{Kind: manifest.DesktopTurnGitHubJob, RunnerID: "rnr_1"}},
		{ctx, manifest.DesktopTurn{Kind: manifest.DesktopTurnEndToEndTest, Sandbox: "sy-2"}},
		{context.Background(), manifest.DesktopTurn{Kind: manifest.DesktopTurnQA, Sandbox: "sy-3"}},
	} {
		name := next.turn.Sandbox + next.turn.RunnerID
		answer := make(chan taken, 1)
		took[name] = answer
		go func() {
			release, err := lock.Take(next.ctx, next.turn)
			answer <- taken{release, err}
		}()
		line = strings.TrimSuffix(line, " ") + map[bool]string{true: " ", false: ", "}[line == "sy-1 | "] + name
		awaitWhose(t, lock, line)
	}

	leaves()
	if left := <-took["sy-2"]; !errors.Is(left.err, context.Canceled) {
		t.Fatalf("err = %v", left.err)
	}
	awaitWhose(t, lock, "sy-1 | rnr_1, sy-3")
	release()
	first := <-took["rnr_1"]
	if first.err != nil {
		t.Fatal(first.err)
	}
	awaitWhose(t, lock, "rnr_1 | sy-3")
	first.release()
	last := <-took["sy-3"]
	if last.err != nil {
		t.Fatal(last.err)
	}
	awaitWhose(t, lock, "sy-3 | ")
	if since := lock.Turns().Holder.Since; since == "" {
		t.Fatal("a turn says since when")
	}
	last.release()
	awaitWhose(t, lock, "no one | ")
}

func TestAnotherProgramsTurnAndTheAgentsOwnSweepAreNobodysInTheReport(t *testing.T) {
	path := filepath.Join(t.TempDir(), "desktop.lock")
	other, lock := &Lock{Path: path}, &Lock{Path: path}
	release, err := other.Take(context.Background(), manifest.DesktopTurn{})
	if err != nil {
		t.Fatal(err)
	}
	if whose(other) != "no one | " {
		t.Fatalf("turns %q", whose(other))
	}
	took := make(chan func(), 1)
	go func() {
		release, _ := lock.Take(context.Background(), manifest.DesktopTurn{Kind: manifest.DesktopTurnQA, Sandbox: "sy-1"})
		took <- release
	}()
	awaitWhose(t, lock, "no one | sy-1")
	release()
	(<-took)()
}
