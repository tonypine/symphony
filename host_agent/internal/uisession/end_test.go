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

// leaving is an adapter whose Stop answers each of stops in turn (the last from then on), and whose pass
// still holds something of its host's.
type leaving struct {
	Process
	stops     []error
	stopped   *int
	unchecked string
	held      error
}

func (p leaving) Stop() error {
	_ = p.Process.Stop()
	at := min(*p.stopped, len(p.stops)-1)
	*p.stopped++
	return p.stops[at]
}
func (p leaving) AwaitPassEnd(context.Context) (string, error) { return p.unchecked, p.held }

// launching is a launcher of one adapter.
type launching struct{ process Process }

func (l launching) Launch(context.Context, string, Request) (Process, error) {
	if l.process == nil {
		return nil, errors.New("no desktop")
	}
	return l.process, nil
}

// endedPass runs one session of run-1 to its end, with process as its adapter, and answers its server.
func endedPass(t *testing.T, process leaving) *Server {
	t.Helper()
	table := &processTable{}
	process.Process, _ = table.Launch(context.Background(), "", Request{})
	process.stopped = new(int)
	server := &Server{Fetcher: &fakeFetcher{}, Launcher: launching{process}}
	connection, reader, status := open(t, listen(t, server), session("run-1"))
	if !strings.Contains(status, "101") {
		t.Fatal(status)
	}
	skipHeaders(t, reader)
	connection.Close()
	return server
}

func session(pass string) string {
	return `{"adapter":"web-playwright","tree":"` + strings.Repeat("a", 40) + `","pass_id":"` + pass + `"}`
}

func endPass(server *Server, method, body string) (int, string) {
	recorder := httptest.NewRecorder()
	server.ServeHTTP(recorder, httptest.NewRequest(method, EndPath, strings.NewReader(body)))
	return recorder.Code, strings.TrimSpace(recorder.Body.String())
}

func TestAPassesEndWaitsForItsSessionsAndNamesWhatTheyLeft(t *testing.T) {
	table := &processTable{}
	process, _ := table.Launch(context.Background(), "", Request{})
	server := &Server{Fetcher: &fakeFetcher{}, Launcher: launching{leaving{Process: process, stopped: new(int), stops: []error{errors.New("pid 9 (emulator) still running")}, held: errors.New("pid 7 (Symphony) still running")}}}
	connection, reader, status := open(t, listen(t, server), session("run-1"))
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
	want := `{"checked":false,"closed":false,"detail":"pid 9 (emulator) still running\npid 7 (Symphony) still running"}`
	if body := <-ended; body != want {
		t.Fatalf("answered %s", body)
	}
}

// What an adapter's end left and is gone since is not told: the end is the pass's as it is now, asked
// once or again.
func TestAPassesEndIsAsItIsNow(t *testing.T) {
	server := endedPass(t, leaving{stops: []error{errors.New("pid 9 still running"), nil}})
	for range 2 {
		if status, body := endPass(server, http.MethodPost, `{"pass_id":"run-1"}`); status != http.StatusOK || body != `{"checked":true,"closed":true}` {
			t.Fatalf("%d %s", status, body)
		}
	}
}

func TestAPassNoOneLookedAtIsSaidUncheckedWithWhy(t *testing.T) {
	server := endedPass(t, leaving{stops: []error{nil}, unchecked: "the desktop is a person's"})
	if _, body := endPass(server, http.MethodPost, `{"pass_id":"run-1"}`); body != `{"checked":false,"closed":true,"detail":"the desktop is a person's"}` {
		t.Fatal(body)
	}
	// An agent that started since the pass did has no record of it, so it has not looked.
	if _, body := endPass(server, http.MethodPost, `{"pass_id":"run-2"}`); !strings.Contains(body, `"checked":false`) || !strings.Contains(body, "no record of the pass") {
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

func TestAPassWhoseAdapterNeverStartedLeftNothing(t *testing.T) {
	server := &Server{Fetcher: &fakeFetcher{}, Launcher: launching{}}
	if _, _, status := open(t, listen(t, server), session("run-1")); !strings.Contains(status, "502") {
		t.Fatal(status)
	}
	if _, body := endPass(server, http.MethodPost, `{"pass_id":"run-1"}`); body != `{"checked":true,"closed":true}` {
		t.Fatal(body)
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
	ended(nil, nil)
}
