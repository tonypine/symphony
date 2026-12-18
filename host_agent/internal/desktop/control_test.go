//go:build !windows

package desktop

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

func TestARunWaitsWhileAPersonHoldsTheDesktopAndTakesItOnceTheyGiveItBack(t *testing.T) {
	path := filepath.Join(t.TempDir(), "desktop.lock")
	lock, other := &Lock{Path: path}, &Lock{Path: path}
	changed, stop := lock.Watch()
	defer stop()
	before := time.Now()
	release, err := lock.HoldForPerson()
	if err != nil {
		t.Fatal(err)
	}
	<-changed
	if _, err := lock.HoldForPerson(); !errors.Is(err, ErrPersonHolds) {
		t.Fatalf("a second person took the desktop one holds: %v", err)
	}
	if lock.IsRunWaitingForPerson() {
		t.Fatal("a run waits with none asking")
	}
	// The person's hold takes the file too: another program waits as well.
	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	if _, err := other.Take(ctx, manifest.DesktopTurn{}); err == nil {
		t.Fatal("another program took the desktop a person holds")
	}
	cancel()
	took := make(chan func(), 1)
	go func() {
		give, err := lock.Take(context.Background(), manifest.DesktopTurn{Kind: "qa", Sandbox: "sy-1"})
		if err != nil {
			t.Error(err)
		}
		took <- give
	}()
	awaitWhose(t, lock, "no one | sy-1")
	if !lock.IsRunWaitingForPerson() {
		t.Fatal("the run waiting for the person is not told")
	}
	select {
	case <-took:
		t.Fatal("the run took the desktop a person holds")
	case <-time.After(300 * time.Millisecond):
	}
	release()
	release()
	(<-took)()
	if !lock.ControlledSince(before) || lock.ControlledSince(time.Now()) {
		t.Fatal("ControlledSince does not say when the person held it")
	}
}

func TestAPersonTakesADesktopAStepHoldsAndTheStepIsToldToRunAgain(t *testing.T) {
	lock := &Lock{Path: filepath.Join(t.TempDir(), "desktop.lock")}
	give, err := lock.Take(context.Background(), manifest.DesktopTurn{Kind: "qa", Sandbox: "sy-1"})
	if err != nil {
		t.Fatal(err)
	}
	stepStarted := time.Now().Add(-time.Second)
	release, err := lock.HoldForPerson()
	if err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(ControlledHandler(lock))
	defer server.Close()
	ask := func(query string) (int, string) {
		response, err := http.Get(server.URL + ControlledPath + query)
		if err != nil {
			t.Fatal(err)
		}
		defer response.Body.Close()
		body, _ := io.ReadAll(response.Body)
		return response.StatusCode, string(body)
	}
	if status, body := ask("?since=" + stepStarted.Format(time.RFC3339Nano)); status != 200 || !strings.Contains(body, `"controlled":true`) {
		t.Fatalf("%d %s", status, body)
	}
	release()
	give()
	if status, body := ask("?since=" + time.Now().Add(time.Second).Format(time.RFC3339Nano)); status != 200 || !strings.Contains(body, `"controlled":false`) {
		t.Fatalf("%d %s", status, body)
	}
	if status, _ := ask("?since=yesterday"); status != 400 {
		t.Fatalf("a bad time answered %d", status)
	}
	for range maxHolds + 5 {
		release, err := lock.HoldForPerson()
		if err != nil {
			t.Fatal(err)
		}
		release()
	}
	if len(lock.held) != maxHolds {
		t.Fatalf("%d holds kept", len(lock.held))
	}
}

func TestWhenTheTurnUnderAPersonEndsTheLockFileStaysTheirsSoNoOtherProgramTakesTheDesktop(t *testing.T) {
	path := filepath.Join(t.TempDir(), "desktop.lock")
	lock, other := &Lock{Path: path}, &Lock{Path: path}
	give, err := lock.Take(context.Background(), manifest.DesktopTurn{Kind: "qa", Sandbox: "sy-1"})
	if err != nil {
		t.Fatal(err)
	}
	release, err := lock.HoldForPerson()
	if err != nil {
		t.Fatal(err)
	}
	give()
	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel()
	if took, err := other.Take(ctx, manifest.DesktopTurn{}); err == nil {
		took()
		t.Fatal("another program took the desktop a person holds once the turn under them ended")
	}
	release()
	took, err := other.Take(context.Background(), manifest.DesktopTurn{})
	if err != nil {
		t.Fatalf("the person gave the desktop back but the file stayed held: %v", err)
	}
	took()
}

// When a program outside the agent holds the lock's file as a person takes the desktop, the file is the person's as soon as
// that program lets go: a third program does not take the desktop the person holds.
func TestWhenAnotherProgramLetsGoOfTheLockUnderAPersonTheFileIsTheirs(t *testing.T) {
	path := filepath.Join(t.TempDir(), "desktop.lock")
	lock, outside, third := &Lock{Path: path}, &Lock{Path: path}, &Lock{Path: path}
	letGo, err := outside.Take(context.Background(), manifest.DesktopTurn{})
	if err != nil {
		t.Fatal(err)
	}
	release, err := lock.HoldForPerson()
	if err != nil {
		t.Fatal(err)
	}
	letGo()
	for deadline := time.Now().Add(5 * time.Second); !personHoldsTheFile(lock); time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("the file the program let go of is not the person's")
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*lockPoll)
	defer cancel()
	if took, err := third.Take(ctx, manifest.DesktopTurn{}); err == nil {
		took()
		t.Fatal("a third program took the desktop a person holds once the program under them let go")
	}
	release()
	took, err := third.Take(context.Background(), manifest.DesktopTurn{})
	if err != nil {
		t.Fatalf("the person gave the desktop back but the file stayed held: %v", err)
	}
	took()
}

func personHoldsTheFile(lock *Lock) bool {
	lock.mu.Lock()
	defer lock.mu.Unlock()
	return lock.personFile != nil
}

// A person who gives the desktop back while another program still holds the lock's file does not take it when that program
// lets go.
func TestAPersonWhoGaveTheDesktopBackDoesNotTakeTheFileAProgramLetsGoOfLater(t *testing.T) {
	path := filepath.Join(t.TempDir(), "desktop.lock")
	lock, outside, third := &Lock{Path: path}, &Lock{Path: path}, &Lock{Path: path}
	letGo, err := outside.Take(context.Background(), manifest.DesktopTurn{})
	if err != nil {
		t.Fatal(err)
	}
	release, err := lock.HoldForPerson()
	if err != nil {
		t.Fatal(err)
	}
	release()
	letGo()
	took, err := third.Take(context.Background(), manifest.DesktopTurn{})
	if err != nil {
		t.Fatal(err)
	}
	took()
	if personHoldsTheFile(lock) {
		t.Fatal("the file is kept for a person who gave the desktop back")
	}
}
