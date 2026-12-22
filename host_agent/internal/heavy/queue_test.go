package heavy

import (
	"bufio"
	"context"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// asker is one step's wait: who it was told it waits for, and its turn.
type asker struct {
	told     chan string
	turn     chan func()
	cancel   context.CancelFunc
	finished chan error
}

func ask(queue *Queue, step Step) *asker {
	ctx, cancel := context.WithCancel(context.Background())
	a := &asker{told: make(chan string, 10), turn: make(chan func(), 1), cancel: cancel, finished: make(chan error, 1)}
	go func() {
		giveBack, err := queue.Wait(ctx, step, func(running []string) { a.told <- strings.Join(running, ", ") })
		if err != nil {
			a.finished <- err
			return
		}
		a.turn <- giveBack
	}()
	return a
}

func (a *asker) takesItsTurn(t *testing.T) func() {
	t.Helper()
	select {
	case giveBack := <-a.turn:
		return giveBack
	case <-time.After(5 * time.Second):
		t.Fatal("no turn came")
		return nil
	}
}

func (a *asker) waitsFor(t *testing.T, want string) {
	t.Helper()
	select {
	case got := <-a.told:
		if got != want {
			t.Fatalf("waits for %q, want %q", got, want)
		}
	case <-a.turn:
		t.Fatal("it had its turn at once")
	case <-time.After(5 * time.Second):
		t.Fatalf("it was never told it waits for %q", want)
	}
}

func build(ticket string) Step { return Step{Holder: "web-" + ticket, Name: ticket + "'s build"} }

func TestHeavyStepsGoInOrderOfArrival(t *testing.T) {
	queue := &Queue{}
	queue.SetLimit(1)
	first := ask(queue, build("SY-1")).takesItsTurn(t)
	second := ask(queue, build("SY-2"))
	second.waitsFor(t, "SY-1's build")
	third := ask(queue, build("SY-3"))
	third.waitsFor(t, "SY-1's build")

	first()
	// Given back twice, it is one turn.
	first()
	secondDone := second.takesItsTurn(t)
	third.waitsFor(t, "SY-2's build")
	secondDone()
	third.takesItsTurn(t)()
}

func TestAStepThatGivesUpLeavesTheOnesBehindItTheirPlace(t *testing.T) {
	queue := &Queue{}
	queue.SetLimit(1)
	first := ask(queue, build("SY-1")).takesItsTurn(t)
	second := ask(queue, build("SY-2"))
	second.waitsFor(t, "SY-1's build")
	third := ask(queue, build("SY-3"))
	third.waitsFor(t, "SY-1's build")
	second.cancel()
	if err := <-second.finished; err != context.Canceled {
		t.Fatalf("err %v", err)
	}
	first()
	third.takesItsTurn(t)()
}

// A ticket that runs its tests while its Android session is open would wait for itself.
func TestAHoldersStepsShareOneTurn(t *testing.T) {
	queue := &Queue{}
	queue.SetLimit(1)
	session := ask(queue, Step{Holder: "web-SY-1", Name: "SY-1's Android session"}).takesItsTurn(t)
	other := ask(queue, build("SY-2"))
	other.waitsFor(t, "SY-1's Android session")
	tests := ask(queue, Step{Holder: "web-SY-1", Name: "SY-1's tests"}).takesItsTurn(t)
	other.waitsFor(t, "SY-1's Android session, SY-1's tests")
	session()
	other.waitsFor(t, "SY-1's tests")
	tests()
	other.takesItsTurn(t)()
}

func TestAStepThatMayNotWaitAndAHigherLimitStartAtOnce(t *testing.T) {
	queue := &Queue{}
	free := ask(queue, build("SY-1")).takesItsTurn(t)
	defer free()
	queue.SetLimit(1)
	second := ask(queue, build("SY-2"))
	second.waitsFor(t, "SY-1's build")
	ask(queue, Step{Holder: "web-SY-3", Name: "SY-3's Android session", AtOnce: true}).takesItsTurn(t)()
	queue.SetLimit(2)
	second.takesItsTurn(t)()
}

// connect asks for a turn as a runner does, and reads the answer's lines.
func connect(t *testing.T, server *httptest.Server, body string) (net.Conn, *bufio.Reader) {
	t.Helper()
	connection, err := net.Dial("tcp", server.Listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	_ = connection.SetDeadline(time.Now().Add(10 * time.Second))
	request, _ := http.NewRequest(http.MethodPost, "http://localhost"+Path, strings.NewReader(body))
	if err := request.Write(connection); err != nil {
		t.Fatal(err)
	}
	reader := bufio.NewReader(connection)
	answer, err := http.ReadResponse(reader, request)
	if err != nil || answer.StatusCode != http.StatusSwitchingProtocols {
		t.Fatalf("answer %+v %v", answer, err)
	}
	return connection, reader
}

func TestAClosedConnectionGivesTheTurnBack(t *testing.T) {
	queue := &Queue{}
	queue.SetLimit(1)
	handlers := map[string]http.Handler{"1": Handler(queue, "web-1"), "2": Handler(queue, "web-2"), "3": Handler(queue, "web-3")}
	servers := map[string]*httptest.Server{}
	for name, handler := range handlers {
		servers[name] = httptest.NewServer(handler)
		defer servers[name].Close()
	}
	line := func(reader *bufio.Reader) string {
		text, err := reader.ReadString('\n')
		if err != nil {
			t.Fatal(err)
		}
		return strings.TrimSpace(text)
	}

	first, lines := connect(t, servers["1"], `{"name":"build","ticket":"SY-1"}`)
	if got := line(lines); got != `{"turn":true}` {
		t.Fatalf("first %s", got)
	}
	second, secondLines := connect(t, servers["2"], `{"name":"end-to-end tests","ticket":"SY-2"}`)
	if got := line(secondLines); got != `{"waiting_for":["SY-1's build"]}` {
		t.Fatalf("second %s", got)
	}
	third, thirdLines := connect(t, servers["3"], `{"name":"tests","ticket":"#3"}`)
	if got := line(thirdLines); got != `{"waiting_for":["SY-1's build"]}` {
		t.Fatalf("third %s", got)
	}
	defer third.Close()

	// The one that waited is gone, as a stopped run's is, then the one that ran.
	_ = second.Close()
	_ = first.Close()
	if got := line(thirdLines); got != `{"turn":true}` && got != `{"waiting_for":["SY-2's end-to-end tests"]}` {
		t.Fatalf("third %s", got)
	} else if got != `{"turn":true}` && line(thirdLines) != `{"turn":true}` {
		t.Fatal("the third had no turn")
	}
}

func TestARequestThatNamesNoStepIsRefused(t *testing.T) {
	handler := Handler(&Queue{}, "web-1")
	for name, want := range map[string]int{
		`{`: http.StatusBadRequest, `{"name":"build"}`: http.StatusBadRequest, `{"name":"<b>","ticket":"SY-1"}`: http.StatusBadRequest,
		// A recorder can't be switched.
		`{"name":"build","ticket":"SY-1"}`: http.StatusInternalServerError,
	} {
		recorder := httptest.NewRecorder()
		handler.ServeHTTP(recorder, httptest.NewRequest(http.MethodPost, Path, strings.NewReader(name)))
		if recorder.Code != want {
			t.Errorf("%s: %d, want %d", name, recorder.Code, want)
		}
	}
	recorder := httptest.NewRecorder()
	handler.ServeHTTP(recorder, httptest.NewRequest(http.MethodGet, Path, nil))
	if recorder.Code != http.StatusMethodNotAllowed {
		t.Errorf("GET: %d", recorder.Code)
	}
}
