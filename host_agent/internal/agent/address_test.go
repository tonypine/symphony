package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/status"
)

func addressCommandOf(t *testing.T, address string) commands.Command {
	t.Helper()
	data, err := json.Marshal(map[string]any{"id": 7, "type": commandAgentAddress, "host_id": "hst_1", "url": address})
	if err != nil {
		t.Fatal(err)
	}
	return commands.Command{ID: 7, Type: commandAgentAddress, Data: data}
}

func TestAgentAddressIsStoredAsTheChannelsAddress(t *testing.T) {
	dir := t.TempDir()
	var logs bytes.Buffer
	a := &Agent{ConfigDir: dir, Log: log.New(&logs, "", 0)}
	if err := os.WriteFile(filepath.Join(dir, "url"), []byte("https://old.example/agent\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := a.MoveAddress(addressCommandOf(t, "https://symphony.example.dev/agent")); err != nil {
		t.Fatal(err)
	}
	stored, err := readText(filepath.Join(dir, "url"))
	if err != nil || stored != "https://symphony.example.dev/agent" {
		t.Fatalf("stored %q, %v", stored, err)
	}
	if !strings.Contains(logs.String(), "agent.address to=https://symphony.example.dev/agent outcome=stored") {
		t.Fatalf("logs %q", logs.String())
	}
}

func TestAgentAddressWithoutAnHTTPAddressIsDeclined(t *testing.T) {
	a := &Agent{ConfigDir: t.TempDir(), Log: log.New(io.Discard, "", 0)}
	for _, address := range []string{"", "ftp://symphony.example.dev/agent", "https://"} {
		var declined *commands.Declined
		if err := a.MoveAddress(addressCommandOf(t, address)); !errors.As(err, &declined) {
			t.Fatalf("%q: %v", address, err)
		}
	}
	var declined *commands.Declined
	if err := a.MoveAddress(commands.Command{Type: commandAgentAddress, Data: []byte("{")}); !errors.As(err, &declined) {
		t.Fatalf("unreadable: %v", err)
	}
}

func TestAgentAddressTheAgentCannotStoreIsRefusedToBeTriedAgain(t *testing.T) {
	a := &Agent{ConfigDir: filepath.Join(t.TempDir(), "missing"), Log: log.New(io.Discard, "", 0)}
	err := a.MoveAddress(addressCommandOf(t, "https://symphony.example.dev/agent"))
	var declined *commands.Declined
	if err == nil || errors.As(err, &declined) {
		t.Fatalf("got %v", err)
	}
}

func TestOnceSymphonyHasTheAckTheHostsStreamAndClientMoveToTheNewAddress(t *testing.T) {
	var mu sync.Mutex
	var oldPaths, newPaths []string
	record := func(paths *[]string, serve func(w http.ResponseWriter, r *http.Request)) http.HandlerFunc {
		return func(w http.ResponseWriter, r *http.Request) {
			mu.Lock()
			*paths = append(*paths, r.Method+" "+r.URL.Path)
			mu.Unlock()
			serve(w, r)
		}
	}
	var newServer *httptest.Server
	oldServer := httptest.NewServer(record(&oldPaths, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/agent/commands" {
			w.Header().Set("Content-Type", "text/event-stream")
			_, _ = io.WriteString(w, `id: 7`+"\n"+`data: {"id":7,"type":"agent.address","host_id":"hst_1","url":"`+newServer.URL+`/agent"}`+"\n\n")
			w.(http.Flusher).Flush()
			<-r.Context().Done()
			return
		}
		_, _ = io.WriteString(w, "{}")
	}))
	newServer = httptest.NewServer(record(&newPaths, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/agent/commands" {
			w.Header().Set("Content-Type", "text/event-stream")
			w.(http.Flusher).Flush()
			<-r.Context().Done()
			return
		}
		_, _ = io.WriteString(w, "{}")
	}))
	t.Cleanup(oldServer.Close)
	t.Cleanup(newServer.Close)

	dir := t.TempDir()
	a := &Agent{ConfigDir: dir, Log: log.New(io.Discard, "", 0), Board: status.NewBoard("test")}
	a.client = channel.New(oldServer.URL+"/agent", "agc_1.secret")
	a.commandStream = commands.New(oldServer.URL+"/agent", "agc_1.secret", log.New(io.Discard, "", 0))
	a.commandStream.Answered = a.commandAnswered
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		done <- a.commandStream.Run(ctx, func(command commands.Command) error { return a.handleHostCommand(ctx, command) })
	}()
	deadline := time.Now().Add(2 * time.Second)
	for {
		mu.Lock()
		reconnected := len(newPaths) > 0
		mu.Unlock()
		if reconnected {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the stream never connected at the new address")
		}
		time.Sleep(2 * time.Millisecond)
	}
	cancel()
	<-done
	mu.Lock()
	defer mu.Unlock()
	if strings.Join(oldPaths, ",") != "GET /agent/commands,POST /agent/commands/7/ack" || newPaths[0] != "GET /agent/commands" {
		t.Fatalf("old %v, new %v", oldPaths, newPaths)
	}
	if a.client.BaseURL != newServer.URL+"/agent" {
		t.Fatalf("client at %s", a.client.BaseURL)
	}
	if stored, _ := readText(filepath.Join(dir, "url")); stored != newServer.URL+"/agent" {
		t.Fatalf("stored %q", stored)
	}
}

func TestAMachineTakesAgentAddressToo(t *testing.T) {
	a := &Agent{ConfigDir: t.TempDir(), Log: log.New(io.Discard, "", 0)}
	if err := a.HandleVM(context.Background(), addressCommandOf(t, "https://symphony.example.dev/agent")); err != nil {
		t.Fatal(err)
	}
	if stored, _ := readText(filepath.Join(a.ConfigDir, "url")); stored != "https://symphony.example.dev/agent" {
		t.Fatalf("stored %q", stored)
	}
}

func TestADeclinedOrOtherCommandMovesNothing(t *testing.T) {
	a := &Agent{}
	a.reconnectAtAddress(commands.Command{Type: commandAgentUpdate}, nil)
	a.reconnectAtAddress(addressCommandOf(t, "https://symphony.example.dev/agent"), commands.Decline("no"))
	a.reconnectAtAddress(commands.Command{Type: commandAgentAddress, Data: []byte("{")}, nil)
}
