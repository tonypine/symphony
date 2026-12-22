package vmsessioncli

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

type terminal struct {
	cols, rows int
	resized    chan struct{}
	raw        bool
}

func (t *terminal) Size() (int, int) { return t.cols, t.rows }
func (t *terminal) Raw() (func(), error) {
	t.raw = true
	return func() { t.raw = false }, nil
}
func (t *terminal) Resized() <-chan struct{} { return t.resized }

// control is Symphony's control API for one shell: it opens it, streams what it printed and keeps what came in.
type control struct {
	mu     sync.Mutex
	opened map[string]any
	inputs []map[string]any
	ended  bool
	typed  chan struct{}
}

func (c *control) serve(t *testing.T) *httptest.Server {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /api/v1/control/infrastructure/sessions", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer token" {
			t.Errorf("authorization %q", r.Header.Get("Authorization"))
		}
		var asked map[string]any
		_ = json.NewDecoder(r.Body).Decode(&asked)
		c.mu.Lock()
		c.opened = asked
		c.mu.Unlock()
		if asked["vm"] == "nowhere" {
			w.WriteHeader(422)
			_, _ = w.Write([]byte(`{"error":{"code":"operator_session_refused","message":"Symphony knows no host \"nowhere\"."}}`))
			return
		}
		_, _ = w.Write([]byte(`{"session_id":"vms-1","host_id":"h","name":"linux-1"}`))
	})
	mux.HandleFunc("GET /api/v1/control/infrastructure/sessions/vms-1/output", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(200)
		_, _ = w.Write([]byte(`{"number":1,"output":"` + "aGVsbG8K" + `"}` + "\n{}\n"))
		w.(http.Flusher).Flush()
		<-c.typed
		_, _ = w.Write([]byte(`{"ended":{"exit_status":3,"cause":null}}` + "\n"))
	})
	mux.HandleFunc("POST /api/v1/control/infrastructure/sessions/vms-1/input", func(w http.ResponseWriter, r *http.Request) {
		var frame map[string]any
		_ = json.NewDecoder(r.Body).Decode(&frame)
		c.mu.Lock()
		c.inputs = append(c.inputs, frame)
		if len(c.inputs) == 2 {
			close(c.typed)
		}
		c.mu.Unlock()
		_, _ = w.Write([]byte(`{"ok":true}`))
	})
	mux.HandleFunc("POST /api/v1/control/infrastructure/sessions/vms-1/end", func(w http.ResponseWriter, r *http.Request) {
		c.mu.Lock()
		c.ended = true
		c.mu.Unlock()
		_, _ = w.Write([]byte(`{"ok":true}`))
	})
	server := httptest.NewServer(mux)
	t.Cleanup(server.Close)
	return server
}

func session(t *testing.T, url, vm string) Session {
	folder := t.TempDir()
	tokenFile := filepath.Join(folder, "token")
	_ = os.WriteFile(tokenFile, []byte("token\n"), 0o600)
	path := filepath.Join(folder, "session.json")
	data, _ := json.Marshal(map[string]string{"control_url": url + "/", "token_file": tokenFile, "vm": vm, "person": "tony"})
	_ = os.WriteFile(path, data, 0o600)
	read, err := ReadSession(path)
	if err != nil {
		t.Fatal(err)
	}
	return read
}

func TestAShellOpensSizedAsTheTerminalCarriesWhatIsTypedAndEachResizeAndEndsWithItsStatus(t *testing.T) {
	t.Setenv("SYMPHONY_CONTROL_TOKEN", "")
	c := &control{typed: make(chan struct{})}
	server := c.serve(t)
	console := &terminal{cols: 120, rows: 30, resized: make(chan struct{}, 1)}
	typed, typing := io.Pipe()
	go func() {
		_, _ = typing.Write([]byte("ls\r"))
		time.Sleep(50 * time.Millisecond)
		console.cols = 100
		console.resized <- struct{}{}
	}()
	var printed bytes.Buffer
	status, why := Carry(context.Background(), session(t, server.URL, "linux-1"), console, typed, &printed)
	if status != 3 || why != "" || printed.String() != "hello\n" {
		t.Fatalf("status %d, why %q, printed %q", status, why, printed.String())
	}
	if console.raw {
		t.Fatal("the terminal was left raw")
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.opened["cols"] != float64(120) || c.opened["rows"] != float64(30) || c.opened["kind"] != "shell" || c.opened["person"] != "tony" {
		t.Fatalf("opened with %v", c.opened)
	}
	joined, _ := json.Marshal(c.inputs)
	if !strings.Contains(string(joined), `"input":"bHMN"`) || !strings.Contains(string(joined), `"cols":100`) {
		t.Fatalf("inputs %s", joined)
	}
}

func TestAShellSymphonyRefusesSaysWhy(t *testing.T) {
	c := &control{typed: make(chan struct{})}
	server := c.serve(t)
	status, why := Carry(context.Background(), session(t, server.URL, "nowhere"), &terminal{cols: 80, rows: 24}, strings.NewReader(""), io.Discard)
	if status != StatusLost || !strings.Contains(why, `no host "nowhere"`) {
		t.Fatalf("status %d, why %q", status, why)
	}
}

func TestTheEndOfWhatIsTypedEndsTheShell(t *testing.T) {
	c := &control{typed: make(chan struct{})}
	server := c.serve(t)
	carrier := &carrier{session: session(t, server.URL, "linux-1"), token: "token", http: http.DefaultClient, id: "vms-1"}
	carrier.sendInput(context.Background(), strings.NewReader(""))
	if !c.ended {
		t.Fatal("the end was not sent")
	}
}

func TestTypingSymphonyIsBusyForIsSentAgainAndTypingItRefusesEndsTheShellSayingWhy(t *testing.T) {
	var mu sync.Mutex
	answers := []int{503, 503, 200, 409}
	var typed []string
	ended := make(chan struct{})
	mux := http.NewServeMux()
	mux.HandleFunc("POST /api/v1/control/infrastructure/sessions", func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`{"session_id":"vms-1"}`))
	})
	mux.HandleFunc("GET /api/v1/control/infrastructure/sessions/vms-1/output", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(200)
		w.(http.Flusher).Flush()
		<-ended
		_, _ = w.Write([]byte(`{"ended":{"exit_status":0,"cause":"The person closed the session."}}` + "\n"))
	})
	mux.HandleFunc("POST /api/v1/control/infrastructure/sessions/vms-1/input", func(w http.ResponseWriter, r *http.Request) {
		var frame map[string][]byte
		_ = json.NewDecoder(r.Body).Decode(&frame)
		mu.Lock()
		defer mu.Unlock()
		status := answers[0]
		answers = answers[1:]
		typed = append(typed, string(frame["input"]))
		w.WriteHeader(status)
		_, _ = w.Write([]byte(`{"error":{"code":"x","message":"The session has ended."}}`))
	})
	mux.HandleFunc("POST /api/v1/control/infrastructure/sessions/vms-1/end", func(w http.ResponseWriter, r *http.Request) {
		close(ended)
		_, _ = w.Write([]byte(`{"ok":true}`))
	})
	server := httptest.NewServer(mux)
	t.Cleanup(server.Close)
	reader, writer := io.Pipe()
	go func() {
		_, _ = writer.Write([]byte("ls\r"))
		_, _ = writer.Write([]byte("pwd\r"))
	}()
	status, why := Carry(context.Background(), session(t, server.URL, "linux-1"), &terminal{cols: 80, rows: 24, resized: make(chan struct{})}, reader, io.Discard)
	if status != StatusLost || why != "\r\nWhat you typed could not reach Symphony (The session has ended.): the shell is ended." {
		t.Fatalf("status %d, why %q", status, why)
	}
	mu.Lock()
	defer mu.Unlock()
	if strings.Join(typed, "|") != "ls\r|ls\r|ls\r|pwd\r" {
		t.Fatalf("typed %q", typed)
	}
}

func TestAWriteSymphonyStaysBusyForIsGivenUpAfterItsTries(t *testing.T) {
	tries := 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		tries++
		w.WriteHeader(503)
	}))
	t.Cleanup(server.Close)
	c := &carrier{session: session(t, server.URL, "linux-1"), token: "token", http: http.DefaultClient, id: "vms-1"}
	if err := c.postAgain(context.Background(), "input", map[string]any{}); err == nil || err.Error() != "Symphony answered 503" || tries != busyTries {
		t.Fatalf("err %v after %d tries", err, tries)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	c.busyWait = time.Hour
	if err := c.postAgain(ctx, "input", map[string]any{}); err == nil {
		t.Fatal("a cancelled write was sent on")
	}
}
