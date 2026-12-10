package installui

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/setup"
	"github.com/tonypine/symphony/host_agent/internal/status"
)

// agentServer is the agent's pages at a test address; answer answers the pairing form.
func agentServer(t *testing.T, answer func(w http.ResponseWriter, r *http.Request)) *AgentPage {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/status.json":
			_ = json.NewEncoder(w).Encode(status.Snapshot{WaitingForPairing: true, VMError: "offline"})
		case "/setup/pair":
			answer(w, r)
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(server.Close)
	return &AgentPage{Address: strings.TrimPrefix(server.URL, "http://"), HTTP: server.Client()}
}

func TestTheWindowReadsTheAgentsStatus(t *testing.T) {
	page := agentServer(t, nil)
	snapshot, err := page.Snapshot(context.Background())
	if err != nil || !snapshot.WaitingForPairing || snapshot.VMError != "offline" {
		t.Fatalf("%+v, %v", snapshot, err)
	}
	page.Address = "127.0.0.1:1"
	if _, err := page.Snapshot(context.Background()); err == nil {
		t.Fatal("no agent")
	}
	if NewAgentPage().Address != status.Address {
		t.Fatal("the agent's own address")
	}
}

func TestTheCodeGoesThroughTheSetupFormAskingForJSON(t *testing.T) {
	page := agentServer(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.Header.Get("Accept") != "application/json" || r.Header.Get("Origin") != "http://"+r.Host || r.PostFormValue("code") != "B9QT-AK8C" {
			t.Errorf("request %s %v", r.Method, r.Header)
		}
		w.WriteHeader(http.StatusNoContent)
	})
	if err := page.Pair(context.Background(), "B9QT-AK8C"); err != nil {
		t.Fatal(err)
	}
}

func TestEveryRefusalIsSaidInPlainWords(t *testing.T) {
	cases := []struct {
		refusal setup.Refusal
		want    string
	}{
		{setup.Refusal{Code: "expired", Message: "This code has expired: mint another in Symphony."}, "This code has expired. Get a new one in Symphony."},
		{setup.Refusal{Code: "used"}, "This code was already used. Get a new one in Symphony."},
		{setup.Refusal{Code: "unknown"}, "Symphony doesn't know this code. Check it and try again."},
		{setup.Refusal{Code: "too_many_attempts"}, "Too many wrong codes. Try again in 10 minutes."},
		{setup.Refusal{Code: setup.RefusedUnreachable, Message: setup.Unreachable}, "Symphony didn't answer. Check this PC's connection and try again."},
		{setup.Refusal{Code: "other", Message: "Disk full."}, "Disk full."},
		{setup.Refusal{Code: "pairing_closed"}, "Symphony refused the code (pairing_closed)."},
	}
	for _, c := range cases {
		page := agentServer(t, func(w http.ResponseWriter, _ *http.Request) {
			w.WriteHeader(http.StatusUnprocessableEntity)
			_ = json.NewEncoder(w).Encode(c.refusal)
		})
		err := page.Pair(context.Background(), "B9QT-AK8C")
		var pairing *PairingError
		if !errors.As(err, &pairing) || pairing.Code != c.refusal.Code || plainError(err) != c.want {
			t.Fatalf("%+v: %v", c.refusal, err)
		}
	}

	// A machine paired already is joined.
	page := agentServer(t, func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusUnprocessableEntity)
		_ = json.NewEncoder(w).Encode(setup.Refusal{Code: setup.RefusedAlreadyPaired})
	})
	if err := page.Pair(context.Background(), "B9QT-AK8C"); err != nil {
		t.Fatal(err)
	}

	// An agent that does not answer, or not with JSON.
	page = agentServer(t, func(w http.ResponseWriter, _ *http.Request) { http.Error(w, "<html>", http.StatusInternalServerError) })
	if err := page.Pair(context.Background(), "B9QT-AK8C"); plainError(err) != "The agent didn't answer. Try again." {
		t.Fatalf("not JSON: %v", err)
	}
	page.Address = "127.0.0.1:1"
	if err := page.Pair(context.Background(), "B9QT-AK8C"); plainError(err) != "The agent didn't answer. Try again." {
		t.Fatalf("no agent: %v", err)
	}
	if plainError(errors.New("other")) != "other" {
		t.Fatal("any other error")
	}
}
