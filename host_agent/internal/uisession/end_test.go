package uisession

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"sync/atomic"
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
func (p leaving) PassHold() string                             { return "what it holds" }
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

// holding is an adapter of a pass that holds hold, which takes takes to look at.
type holding struct {
	leaving
	hold   string
	takes  time.Duration
	looked *atomic.Int32
}

func (p holding) PassHold() string { return p.hold }
func (p holding) AwaitPassEnd(context.Context) (string, error) {
	p.looked.Add(1)
	time.Sleep(p.takes)
	return "", p.held
}

// A pass that started its app many times holds the desktop once: it is looked at once, and the limit answers
// with the name of what is known to run and of what was still being looked at.
func TestAPassOfManySessionsIsLookedAtOnceAndAnsweredByTheLimitWithWhatIsKnown(t *testing.T) {
	within := endWithin
	endWithin = 400 * time.Millisecond
	t.Cleanup(func() { endWithin = within })
	var looked atomic.Int32
	desktop := holding{hold: "the desktop", takes: 100 * time.Millisecond, looked: &looked, leaving: leaving{held: errors.New("QA (pid 7) still running"), stops: []error{nil}}}
	server := &Server{}
	for range 6 {
		server.startOfSession("run-1")(desktop, nil)
	}
	if _, body := endPass(server, http.MethodPost, `{"pass_id":"run-1"}`); body != `{"checked":false,"closed":false,"detail":"QA (pid 7) still running"}` || looked.Load() != 1 {
		t.Fatalf("looked %d times: %s", looked.Load(), body)
	}

	server.startOfSession("run-1")(holding{hold: "the emulator", takes: 600 * time.Millisecond, looked: new(atomic.Int32)}, nil)
	started := time.Now()
	_, body := endPass(server, http.MethodPost, `{"pass_id":"run-1"}`)
	if want := `QA (pid 7) still running\nthe host was still looking at the emulator: context deadline exceeded`; !strings.Contains(body, want) || !strings.Contains(body, `"closed":false`) {
		t.Fatalf("%s", body)
	}
	if took := time.Since(started); took > 590*time.Millisecond {
		t.Fatalf("answered after %s", took)
	}
}

// A runner that is gone asks nothing: the host ends its passes, and tells each until nothing is left. One
// the runner was answered about is told by the runner.
func TestAPassNoRunnerAskedAboutIsEndedAndToldByTheHost(t *testing.T) {
	for name, test := range map[string]struct {
		process leaving
		asked   bool
		want    []UntoldEnd
	}{
		"closed":        {process: leaving{stops: []error{nil}}, want: []UntoldEnd{{Pass: "run-1"}}},
		"not checked":   {process: leaving{stops: []error{nil}, unchecked: "no one looked"}, want: []UntoldEnd{{Pass: "run-1", Unchecked: "no one looked"}}},
		"ends later":    {process: leaving{stops: []error{errors.New("pid 7 runs"), nil}}, want: []UntoldEnd{{Pass: "run-1"}}},
		"ends at last":  {process: leaving{stops: []error{errors.New("a"), errors.New("pid 7 runs"), nil}}, want: []UntoldEnd{{Pass: "run-1", Left: StillRunning{Programs: []string{"adapter 0"}, Detail: "pid 7 runs"}}, {Pass: "run-1"}}},
		"told a runner": {process: leaving{stops: []error{nil}, unchecked: "no one looked"}, asked: true},
	} {
		t.Run(name, func(t *testing.T) {
			server := endedPass(t, test.process)
			if test.asked {
				endPass(server, http.MethodPost, `{"pass_id":"run-1"}`)
			}
			var told []UntoldEnd
			server.EndUntold(time.Millisecond, func(end UntoldEnd) { told = append(told, end) })
			server.EndUntold(time.Millisecond, func(UntoldEnd) { t.Error("a pass was told twice") })
			if !reflect.DeepEqual(told, test.want) {
				t.Fatalf("told %+v", told)
			}
		})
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

// Nothing is known to run: the pass is not checked, which is no fault, and the host looks until it knows.
func TestAPassWhoseSessionDoesNotEndInTimeIsSaidNotChecked(t *testing.T) {
	within := endWithin
	endWithin = 30 * time.Millisecond
	t.Cleanup(func() { endWithin = within })
	server := &Server{Launcher: &processTable{}}
	ended := server.startOfSession("run-1")
	if _, body := endPass(server, http.MethodPost, `{"pass_id":"run-1"}`); !strings.HasPrefix(body, `{"checked":false,"closed":true,`) || !strings.Contains(body, "a session of the pass had not ended") {
		t.Fatal(body)
	}
	ended2 := server.startOfSession("run-2")
	var told []UntoldEnd
	server.passes["run-1"].told = true
	server.EndUntold(time.Millisecond, func(end UntoldEnd) {
		if told = append(told, end); len(told) == 1 {
			ended2(nil, nil)
		}
	})
	if len(told) != 2 || told[0].Left != nil || !strings.Contains(told[0].Unchecked, "had not ended") || told[1].Left != nil || told[1].Unchecked != "" {
		t.Fatalf("told %+v", told)
	}
	ended(nil, nil)
}

// A look that ran out of time says what was still being looked at, and is no fault; nor is a process list that
// could not be read. What is known to run beside them is one, and names them.
func TestWhatWasNotLookedAtIsNoFault(t *testing.T) {
	within := endWithin
	endWithin = 50 * time.Millisecond
	t.Cleanup(func() { endWithin = within })
	slow := &Server{}
	slow.startOfSession("run-1")(holding{hold: "the emulator", takes: 200 * time.Millisecond, looked: new(atomic.Int32)}, nil)
	if _, body := endPass(slow, http.MethodPost, `{"pass_id":"run-1"}`); body != `{"checked":false,"closed":true,"detail":"the host was still looking at the emulator: context deadline exceeded"}` {
		t.Fatal(body)
	}
	unread := NotChecked{Why: "the processes could not be listed"}
	server := endedPass(t, leaving{stops: []error{unread}})
	if _, body := endPass(server, http.MethodPost, `{"pass_id":"run-1"}`); body != `{"checked":false,"closed":true,"detail":"the processes could not be listed"}` {
		t.Fatal(body)
	}
	server = endedPass(t, leaving{stops: []error{errors.Join(unread, StillRunning{Programs: []string{"/QA"}, Detail: "QA (pid 7) still running"})}})
	if _, body := endPass(server, http.MethodPost, `{"pass_id":"run-1"}`); body != `{"checked":false,"closed":false,"detail":"QA (pid 7) still running\nthe processes could not be listed"}` {
		t.Fatal(body)
	}
}

// A pass opened again under its name (a base opened twice, a run started again) is the later runner's: what it has
// is ended and told when that one is gone too, and not while it lives.
func TestAPassOpenedAgainIsTheLaterRunnersToEnd(t *testing.T) {
	server := endedPass(t, leaving{stops: []error{nil}})
	if _, body := endPass(server, http.MethodPost, `{"pass_id":"run-1"}`); body != `{"checked":true,"closed":true}` {
		t.Fatal(body)
	}
	again := server.startOfSession("run-1")
	var looked atomic.Int32
	again(holding{hold: "the base", looked: &looked, leaving: leaving{stops: []error{nil}}}, nil)
	ended := 0
	server.EndUntold(time.Millisecond, func(UntoldEnd) { ended++ })
	if ended != 1 || looked.Load() != 1 {
		t.Fatalf("told %d times, looked %d", ended, looked.Load())
	}

	// The host still ends what an earlier runner left as a later one opens the pass: it leaves it alone.
	left := StillRunning{Programs: []string{"/QA"}, Detail: "QA still running"}
	held := holding{hold: "the desktop", looked: new(atomic.Int32), leaving: leaving{stops: []error{nil}, held: left}}
	server = &Server{}
	server.startOfSession("run-2")(held, nil)
	ends := make(chan UntoldEnd, 1000)
	go server.EndUntold(time.Millisecond, func(end UntoldEnd) { ends <- end })
	if first := <-ends; first.Left == nil {
		t.Fatalf("%+v", first)
	}
	server.startOfSession("run-2")
	time.Sleep(50 * time.Millisecond)
	for len(ends) > 0 {
		<-ends
	}
	time.Sleep(50 * time.Millisecond)
	if len(ends) != 0 {
		t.Fatalf("a live runner's pass was told: %+v", <-ends)
	}
}

// One pass whose app will not go keeps no other from being ended and told.
func TestEachPassIsEndedWhateverTheOthersDo(t *testing.T) {
	server := &Server{}
	stuck := holding{hold: "the desktop", takes: 10 * time.Second, looked: new(atomic.Int32)}
	server.startOfSession("run-1")(stuck, nil)
	server.startOfSession("run-1.qa-base")(holding{hold: "the desktop", looked: new(atomic.Int32)}, nil)
	ends := make(chan UntoldEnd, 10)
	go server.EndUntold(time.Millisecond, func(end UntoldEnd) { ends <- end })
	select {
	case end := <-ends:
		if end.Pass != "run-1.qa-base" || end.Left != nil || end.Unchecked != "" {
			t.Fatalf("%+v", end)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the base was not ended while its run's app is looked at")
	}
}
