package agent

import (
	"bytes"
	"context"
	"errors"
	"io"
	"log"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
)

// anthropic is a fake of Anthropic's releases: it fails while failures are left, serves wrong
// bytes while wrong is set, and counts what it was asked.
type anthropic struct {
	mu       sync.Mutex
	asked    int
	failures int
	wrong    bool
}

func (a *anthropic) download(_ context.Context, _, _ string, out io.Writer) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.asked++
	if a.failures > 0 {
		a.failures--
		return errors.New("GET claude: 503 Service Unavailable")
	}
	if a.wrong {
		_, err := out.Write([]byte("not claude"))
		return err
	}
	_, err := out.Write(claudeCodeBinary)
	return err
}

func (a *anthropic) count() int {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.asked
}

func keeper(t *testing.T, fake *anthropic) (*ClaudeCodeKeeper, chan struct{}, *bytes.Buffer) {
	t.Helper()
	changed := make(chan struct{}, 100)
	var logs bytes.Buffer
	return &ClaudeCodeKeeper{
		Cache: &runnerrelease.Cache{Root: filepath.Join(t.TempDir(), "runners")}, Download: fake.download,
		Changed: func() { changed <- struct{}{} }, Log: log.New(&logs, "", 0),
		MinBackoff: 20 * time.Millisecond, MaxBackoff: 40 * time.Millisecond,
	}, changed, &logs
}

func pinned(version string) *channel.ClaudeCodePin {
	return &channel.ClaudeCodePin{Version: version, Platform: "linux-amd64", SHA256: claudeCodeDigest}
}

// waitFor waits until the keeper's status is in state.
func waitFor(t *testing.T, k *ClaudeCodeKeeper, state string) manifest.ClaudeCodeStatus {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for {
		if status := k.Status(); status != nil && status.State == state {
			return *status
		}
		if time.Now().After(deadline) {
			t.Fatalf("status %+v, want %s", k.Status(), state)
		}
		time.Sleep(2 * time.Millisecond)
	}
}

func TestThePinnedClaudeCodeIsFetchedOnceAndReady(t *testing.T) {
	fake := &anthropic{}
	k, changed, _ := keeper(t, fake)
	if k.Status() != nil || k.Folder() != "" {
		t.Fatal("a status before any pin")
	}
	k.Want(nil)
	k.Want(&channel.ClaudeCodePin{})
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		k.Run(ctx)
		close(done)
	}()
	k.Want(pinned("2.1.337"))
	if status := waitFor(t, k, manifest.ClaudeCodeReady); status.Version != "2.1.337" || status.Error != "" {
		t.Fatalf("status %+v", status)
	}
	if k.Folder() != runnerrelease.ClaudeCodeFolder("2.1.337") || len(changed) < 2 {
		t.Fatalf("folder %q, %d changes", k.Folder(), len(changed))
	}
	// The same pin again changes nothing and fetches nothing.
	k.Want(pinned("2.1.337"))
	time.Sleep(30 * time.Millisecond)
	if fake.count() != 1 {
		t.Fatalf("asked %d times", fake.count())
	}
	cancel()
	<-done
}

func TestAFailedFetchIsTriedAgainWithABackoffThatTheStatusShows(t *testing.T) {
	fake := &anthropic{failures: 3}
	k, _, logs := keeper(t, fake)
	var statesMu sync.Mutex
	var states []string
	k.Changed = func() {
		statesMu.Lock()
		defer statesMu.Unlock()
		states = append(states, k.Status().State)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		k.Run(ctx)
		close(done)
	}()
	k.Want(pinned("2.1.337"))
	retrying := waitFor(t, k, manifest.ClaudeCodeRetrying)
	if !strings.Contains(retrying.Error, "503") || retrying.NextAttemptAt == "" {
		t.Fatalf("status %+v", retrying)
	}
	if _, err := time.Parse(time.RFC3339, retrying.NextAttemptAt); err != nil {
		t.Fatal(err)
	}
	waitFor(t, k, manifest.ClaudeCodeReady)
	if fake.count() != 4 || !strings.Contains(logs.String(), "again at") {
		t.Fatalf("asked %d", fake.count())
	}
	// Each retry first says it is fetching again: no next attempt stays reported once past.
	statesMu.Lock()
	reported := strings.Join(states, " ")
	statesMu.Unlock()
	if !strings.Contains(reported, "retrying fetching retrying fetching") || !strings.HasSuffix(reported, "fetching ready") {
		t.Fatalf("reported %s", reported)
	}
	cancel()
	<-done
}

func TestAChecksumMismatchIsNotTriedAgainUntilThePinChanges(t *testing.T) {
	fake := &anthropic{wrong: true}
	k, _, _ := keeper(t, fake)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		k.Run(ctx)
		close(done)
	}()
	k.Want(pinned("2.1.337"))
	mismatch := waitFor(t, k, manifest.ClaudeCodeMismatch)
	if !strings.Contains(mismatch.Error, "SHA-256") || mismatch.NextAttemptAt != "" {
		t.Fatalf("status %+v", mismatch)
	}
	time.Sleep(60 * time.Millisecond)
	if fake.count() != 1 {
		t.Fatalf("a mismatch was fetched again: %d", fake.count())
	}
	fake.mu.Lock()
	fake.wrong = false
	fake.mu.Unlock()
	k.Want(pinned("2.1.400"))
	if status := waitFor(t, k, manifest.ClaudeCodeReady); status.Version != "2.1.400" {
		t.Fatalf("status %+v", status)
	}
	cancel()
	<-done
}

func TestARetryWaitEndsWithTheAgent(t *testing.T) {
	fake := &anthropic{failures: 100}
	k, _, _ := keeper(t, fake)
	k.MinBackoff, k.MaxBackoff = time.Hour, time.Hour
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		k.Run(ctx)
		close(done)
	}()
	k.Want(pinned("2.1.337"))
	waitFor(t, k, manifest.ClaudeCodeRetrying)
	cancel()
	<-done

	// The defaults, a pin replaced while a fetch was on its way, and a long reason cut short.
	idle := &ClaudeCodeKeeper{}
	idle.settle(*pinned("2.1.337"), manifest.ClaudeCodeStatus{State: manifest.ClaudeCodeReady})
	if idle.Status() != nil {
		t.Fatal("a status settled for a pin no longer wanted")
	}
	stopped, stop := context.WithCancel(context.Background())
	stop()
	idle.Run(stopped)
	if got := reason(errors.New(strings.Repeat("x", 400))); len(got) > maxClaudeCodeError+len("…") {
		t.Fatalf("reason of %d bytes", len(got))
	}
}

func TestOnlyAHostWithARunnerCacheKeepsClaudeCode(t *testing.T) {
	cache := &runnerrelease.Cache{Root: t.TempDir()}
	for _, c := range []struct {
		agent *Agent
		keeps bool
	}{
		{&Agent{}, false},
		{&Agent{Sandboxes: plainDriver{}}, false},
		{&Agent{Sandboxes: plainDriver{}, Runners: cache}, true},
	} {
		if c.agent.keepsClaudeCode() != c.keeps {
			t.Errorf("%+v keeps %v", c.agent, !c.keeps)
		}
	}
}
