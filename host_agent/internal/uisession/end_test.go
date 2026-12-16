package uisession

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// heldHost is a launcher whose one adapter could not be wholly stopped, and whose host still holds
// something of the pass.
type heldHost struct {
	process Process
	checked bool
	held    error
}

type unstoppable struct {
	Process
	left error
}

func (p unstoppable) Stop() error { _ = p.Process.Stop(); return p.left }

func (h heldHost) Launch(context.Context, string, Request) (Process, error) { return h.process, nil }
func (h heldHost) AwaitPassEnd(context.Context, string) (bool, error)       { return h.checked, h.held }

func endPass(server *Server, method, body string) (int, string) {
	recorder := httptest.NewRecorder()
	server.ServeHTTP(recorder, httptest.NewRequest(method, EndPath, strings.NewReader(body)))
	return recorder.Code, strings.TrimSpace(recorder.Body.String())
}

func TestAPassesEndWaitsForItsSessionsAndNamesWhatTheyLeft(t *testing.T) {
	table := &processTable{}
	process, err := table.Launch(context.Background(), "", Request{})
	if err != nil {
		t.Fatal(err)
	}
	server := &Server{Fetcher: &fakeFetcher{}, Launcher: heldHost{process: unstoppable{process, errors.New("pid 9 (emulator) still running")}, checked: true, held: errors.New("pid 7 (Symphony) still running")}}
	connection, reader, status := open(t, listen(t, server), `{"adapter":"web-playwright","tree":"`+strings.Repeat("a", 40)+`","pass_id":"run-1"}`)
	if !strings.Contains(status, "101") {
		t.Fatal(status)
	}
	skipHeaders(t, reader)

	ended := make(chan string, 1)
	go func() { _, body := endPass(server, http.MethodPost, `{"pass_id":"run-1"}`); ended <- body }()
	select {
	case body := <-ended:
		t.Fatalf("answered %s while a session of the pass lived", body)
	case <-time.After(100 * time.Millisecond):
	}
	connection.Close()
	want := `{"checked":true,"closed":false,"detail":"pid 9 (emulator) still running\npid 7 (Symphony) still running"}`
	if body := <-ended; body != want {
		t.Fatalf("answered %s", body)
	}
}

func TestAPassThatLeftNothingIsClosed(t *testing.T) {
	server := &Server{Launcher: heldHost{checked: true}}
	if status, body := endPass(server, http.MethodPost, `{"pass_id":"run-1"}`); status != http.StatusOK || body != `{"checked":true,"closed":true}` {
		t.Fatalf("%d %s", status, body)
	}
	// A launcher that holds nothing past its sessions does not look.
	server = &Server{Launcher: &processTable{}}
	if _, body := endPass(server, http.MethodPost, `{"pass_id":"run-1"}`); body != `{"checked":false,"closed":true}` {
		t.Fatal(body)
	}
	for _, refused := range []struct {
		method, body string
		status       int
	}{{http.MethodGet, "", http.StatusMethodNotAllowed}, {http.MethodPost, "{", http.StatusBadRequest}, {http.MethodPost, `{"pass_id":"../x"}`, http.StatusBadRequest}} {
		if status, _ := endPass(server, refused.method, refused.body); status != refused.status {
			t.Fatalf("%+v answered %d", refused, status)
		}
	}
}

func TestAPassWhoseSessionDoesNotEndIsSaidNotClosed(t *testing.T) {
	within := endWithin
	endWithin = 30 * time.Millisecond
	t.Cleanup(func() { endWithin = within })
	server := &Server{Launcher: &processTable{}}
	ended := server.startOfSession("run-1")
	if _, body := endPass(server, http.MethodPost, `{"pass_id":"run-1"}`); !strings.Contains(body, `"closed":false`) || !strings.Contains(body, "a session of the pass had not ended") {
		t.Fatal(body)
	}
	ended(nil)
}
