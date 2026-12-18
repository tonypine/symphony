//go:build linux || darwin

package vmsession

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os/user"
	"runtime"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/commands"
)

// symphony answers a session's two connections as Symphony does: the person's frames as a stream, one JSON
// object a line, and the frames the session puts out, kept in order.
type symphony struct {
	*httptest.Server
	input  chan map[string]any
	mu     sync.Mutex
	frames []channel.SessionOutput
	ended  chan channel.SessionOutput
	gone   bool
	opens  int
}

func newSymphony(t *testing.T) *symphony {
	s := &symphony{input: make(chan map[string]any, 16), ended: make(chan channel.SessionOutput, 1)}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /agent/sessions/s1/input", func(w http.ResponseWriter, r *http.Request) {
		s.mu.Lock()
		s.opens++
		gone := s.gone
		s.mu.Unlock()
		if gone {
			http.Error(w, `{"error":{"code":"not_found","message":"no session"}}`, 404)
			return
		}
		w.Header().Set("Content-Type", "application/x-ndjson")
		w.WriteHeader(200)
		w.(http.Flusher).Flush()
		for {
			select {
			case frame := <-s.input:
				_ = json.NewEncoder(w).Encode(frame)
				w.(http.Flusher).Flush()
				if frame["end"] == true {
					return
				}
			case <-r.Context().Done():
				return
			}
		}
	})
	mux.HandleFunc("POST /agent/sessions/s1/output", func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Frames []channel.SessionOutput `json:"frames"`
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			t.Errorf("output: %v", err)
		}
		s.mu.Lock()
		s.frames = append(s.frames, body.Frames...)
		s.mu.Unlock()
		for _, frame := range body.Frames {
			if frame.Exit != nil {
				s.ended <- frame
			}
		}
		_, _ = w.Write([]byte(`{"ok":true}`))
	})
	s.Server = httptest.NewServer(mux)
	t.Cleanup(s.Close)
	return s
}

func (s *symphony) printed() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	var out bytes.Buffer
	for _, frame := range s.frames {
		out.Write(frame.Output)
	}
	return out.String()
}

func (s *symphony) sessions(shell bool, desktop Desktop) *Sessions {
	sessions := &Sessions{Symphony: Channel{Client: channel.New(s.URL+"/agent", "credential")}, Desktop: desktop, PictureEvery: 20 * time.Millisecond, LostAfter: time.Second, RetryEvery: 10 * time.Millisecond}
	if shell {
		current, _ := user.Current()
		sessions.Shell = LoginShell(current.Username)
	}
	return sessions
}

func open(t *testing.T, sessions *Sessions, kind string) {
	t.Helper()
	data, _ := json.Marshal(map[string]any{"session_id": "s1", "kind": kind, "cols": 80, "rows": 24})
	if err := sessions.Start(context.Background(), commands.Command{Type: Type, Data: data}); err != nil {
		t.Fatalf("start: %v", err)
	}
}

func waitEnd(t *testing.T, s *symphony) channel.SessionOutput {
	t.Helper()
	select {
	case end := <-s.ended:
		return end
	case <-time.After(10 * time.Second):
		t.Fatalf("the session did not end; printed %q", s.printed())
		return channel.SessionOutput{}
	}
}

func TestAShellRunsWhatIsTypedInItsTerminalSizedAsTheWindowAndEndsWithItsStatus(t *testing.T) {
	s := newSymphony(t)
	sessions := s.sessions(true, nil)
	open(t, sessions, "shell")
	s.input <- map[string]any{"size": map[string]int{"cols": 80, "rows": 24}}
	s.input <- map[string]any{"size": map[string]int{"cols": 132, "rows": 40}}
	s.input <- map[string]any{"input": []byte("stty size; echo hel''lo; exit 3\n")}
	end := waitEnd(t, s)
	sessions.Wait()
	if *end.Exit != 3 {
		t.Fatalf("exit %d, cause %q", *end.Exit, end.Cause)
	}
	printed := s.printed()
	if !strings.Contains(printed, "40 132") || !strings.Contains(printed, "hello") {
		t.Fatalf("printed %q", printed)
	}
}

func TestThePersonEndingTheSessionHangsTheShellUp(t *testing.T) {
	s := newSymphony(t)
	sessions := s.sessions(true, nil)
	open(t, sessions, "shell")
	s.input <- map[string]any{"input": []byte("echo ready\n")}
	for deadline := time.Now().Add(5 * time.Second); !strings.Contains(s.printed(), "ready") && time.Now().Before(deadline); {
		runtime.Gosched()
	}
	s.input <- map[string]any{"end": true}
	end := waitEnd(t, s)
	sessions.Wait()
	if *end.Exit == 0 {
		t.Fatalf("a hung-up shell ended with 0")
	}
	if err := sessions.HoldForUpdate(); err != nil {
		t.Fatalf("hold after the session: %v", err)
	}
	if err := sessions.Start(context.Background(), commands.Command{Type: Type, Data: []byte(`{"session_id":"s2","kind":"shell","cols":80,"rows":24}`)}); err == nil {
		t.Fatal("a session opened while the agent updates")
	}
	sessions.ReleaseUpdateHold()
}

func TestAnUpdateOpensNoNewSessionAndEndsTheOpenOnesSayingWhyOnceInstalled(t *testing.T) {
	s := newSymphony(t)
	sessions := s.sessions(true, nil)
	open(t, sessions, "shell")
	if err := sessions.HoldForUpdate(); err != nil {
		t.Fatalf("an open session held the update off: %v", err)
	}
	if err := sessions.Start(context.Background(), commands.Command{Type: Type, Data: []byte(`{"session_id":"s2","kind":"shell","cols":80,"rows":24}`)}); err == nil {
		t.Fatal("a session opened while the agent updates")
	}
	// Held, the open session goes on: the update may still fail.
	s.input <- map[string]any{"input": []byte("echo ready\n")}
	for deadline := time.Now().Add(5 * time.Second); !strings.Contains(s.printed(), "ready") && time.Now().Before(deadline); {
		runtime.Gosched()
	}
	if !strings.Contains(s.printed(), "ready") {
		t.Fatalf("the held session stopped: printed %q", s.printed())
	}
	sessions.EndForUpdate()
	end := waitEnd(t, s)
	if *end.Exit != StatusLost || end.Cause != UpdateCause {
		t.Fatalf("ended with %d, %q", *end.Exit, end.Cause)
	}
	sessions.ReleaseUpdateHold()
	sessions.Wait()
}

func TestASessionSymphonyNoLongerKnowsEndsLost(t *testing.T) {
	s := newSymphony(t)
	s.gone = true
	sessions := s.sessions(true, nil)
	open(t, sessions, "shell")
	sessions.Wait()
	if s.opens != 1 {
		t.Fatalf("opened %d times", s.opens)
	}
}

func TestASessionItCannotTakeIsDeclined(t *testing.T) {
	sessions := &Sessions{}
	for _, data := range []string{`{}`, `{"session_id":"s","kind":"shell","cols":80,"rows":24}`, `{"session_id":"s","kind":"watch","cols":80,"rows":24}`, `{"session_id":"s","kind":"other","cols":80,"rows":24}`} {
		var declined *commands.Declined
		if err := sessions.Start(context.Background(), commands.Command{Type: Type, Data: []byte(data)}); !errors.As(err, &declined) {
			t.Fatalf("%s: %v", data, err)
		}
	}
}

// desktop is a Mac's desktop whose pictures count up and name their view, and whose hands keep the events they get;
// refuse, when set, is why it refuses control.
type desktop struct {
	mu       sync.Mutex
	pictures int
	views    []string
	events   []string
	held     bool
	waiting  bool
	refuse   error
	changed  chan struct{}
	// stopped is told when the hands stop on their own; sendErr is what a Send answers; pictureErr what a Picture does.
	stopped    chan error
	sendErr    error
	pictureErr error
}

func (d *desktop) Picture(_ context.Context, view string) ([]byte, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.pictureErr != nil {
		return nil, d.pictureErr
	}
	d.pictures++
	d.views = append(d.views, view)
	return []byte{0xff, 0xd8, byte(d.pictures)}, nil
}

func (d *desktop) TakeControl(context.Context) (Hands, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.refuse != nil {
		refusal := d.refuse
		d.refuse = nil
		return nil, refusal
	}
	d.held = true
	return hands{d}, nil
}

func (d *desktop) RunWaiting() bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.waiting
}

func (d *desktop) Watch() (<-chan struct{}, func()) { return d.changed, func() {} }

// until waits for check to hold, as the session's own goroutines get to it.
func (d *desktop) until(t *testing.T, check func(d *desktop) bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for {
		d.mu.Lock()
		held := check(d)
		d.mu.Unlock()
		if held {
			return
		}
		if time.Now().After(deadline) {
			t.Fatal("it never came")
		}
		runtime.Gosched()
	}
}

func (s *symphony) desktopStates() []channel.SessionDesktop {
	s.mu.Lock()
	defer s.mu.Unlock()
	var told []channel.SessionDesktop
	for _, frame := range s.frames {
		if frame.Desktop != nil {
			told = append(told, *frame.Desktop)
		}
	}
	return told
}

type hands struct{ d *desktop }

func (h hands) Send(event json.RawMessage) error {
	h.d.mu.Lock()
	defer h.d.mu.Unlock()
	if h.d.sendErr != nil {
		return h.d.sendErr
	}
	h.d.events = append(h.d.events, string(event))
	return nil
}

func (h hands) Stopped() <-chan error { return h.d.stopped }

func (h hands) Release() {
	h.d.mu.Lock()
	defer h.d.mu.Unlock()
	h.d.held = false
}

func TestAWatchSendsPicturesOfTheViewAskedAndThePersonsHandsWhileTheyHoldControl(t *testing.T) {
	s := newSymphony(t)
	screen := &desktop{changed: make(chan struct{}, 1), refuse: errors.New("this VM has no input helper")}
	sessions := s.sessions(false, screen)
	open(t, sessions, "watch")
	s.input <- map[string]any{"event": map[string]any{"type": "down", "x": 1, "y": 2}}
	// Refused, the person is told why; asked again, it is taken.
	s.input <- map[string]any{"control": "take"}
	s.input <- map[string]any{"view": "app"}
	screen.until(t, func(d *desktop) bool { return slices.Contains(d.views, "app") })
	s.input <- map[string]any{"control": "take"}
	s.input <- map[string]any{"event": map[string]any{"type": "down", "x": 3, "y": 4}}
	screen.until(t, func(d *desktop) bool { return len(d.events) == 1 })
	screen.mu.Lock()
	screen.waiting = true
	screen.mu.Unlock()
	screen.changed <- struct{}{}
	for deadline := time.Now().Add(5 * time.Second); !slices.ContainsFunc(s.desktopStates(), func(d channel.SessionDesktop) bool { return d.RunWaiting }); runtime.Gosched() {
		if time.Now().After(deadline) {
			t.Fatalf("the window was not told a run waits: %+v", s.desktopStates())
		}
	}
	s.input <- map[string]any{"end": true}
	end := waitEnd(t, s)
	sessions.Wait()
	if *end.Exit != 0 {
		t.Fatalf("exit %d", *end.Exit)
	}
	screen.mu.Lock()
	defer screen.mu.Unlock()
	if !strings.Contains(screen.events[0], `"x":3`) {
		t.Fatalf("events %v: only those while control is held reach the desktop", screen.events)
	}
	if screen.held {
		t.Fatal("control was not given back at the end")
	}
	// Taken in the app's view, the whole desktop shows: the person's pointer is placed on it.
	if screen.views[0] != ViewDesktop || !slices.Contains(screen.views, ViewApp) || screen.views[len(screen.views)-1] != ViewDesktop {
		t.Fatalf("views %v", screen.views)
	}
	told := s.desktopStates()
	if told[0].Refusal != "this VM has no input helper" || told[0].Controlled {
		t.Fatalf("the refusal was not told: %+v", told)
	}
	if last := told[len(told)-1]; !last.Controlled || !last.RunWaiting || last.Refusal != "" {
		t.Fatalf("desktop states %+v", told)
	}
}

func TestHandsThatStopOnTheirOwnAreGivenBackAndThePersonToldWhy(t *testing.T) {
	s := newSymphony(t)
	screen := &desktop{changed: make(chan struct{}, 1), stopped: make(chan error, 1)}
	sessions := s.sessions(false, screen)
	open(t, sessions, "watch")
	s.input <- map[string]any{"control": "take"}
	screen.until(t, func(d *desktop) bool { return d.held })
	// While held, the window keeps the whole desktop.
	s.input <- map[string]any{"view": "app"}
	told := func(check func(channel.SessionDesktop) bool) {
		t.Helper()
		for deadline := time.Now().Add(5 * time.Second); !slices.ContainsFunc(s.desktopStates(), check); runtime.Gosched() {
			if time.Now().After(deadline) {
				t.Fatalf("the window was not told: %+v", s.desktopStates())
			}
		}
	}
	refused := func(refusal string) func(channel.SessionDesktop) bool {
		return func(d channel.SessionDesktop) bool { return d.Refusal == refusal && !d.Controlled }
	}
	// A note while held is no refusal: the person still holds the desktop, so Symphony keeps their control.
	told(func(d channel.SessionDesktop) bool {
		return d.Notice == "While you control the desktop, the window shows all of it." && d.Refusal == "" && d.Controlled
	})
	screen.stopped <- errors.New("the input helper stopped: not trusted for Accessibility")
	told(refused("The desktop stopped taking your input: the input helper stopped: not trusted for Accessibility"))
	screen.until(t, func(d *desktop) bool { return !d.held })

	// An event the hands can't take gives them back too.
	s.input <- map[string]any{"control": "take"}
	screen.until(t, func(d *desktop) bool { return d.held })
	screen.mu.Lock()
	screen.sendErr = errors.New("broken pipe")
	screen.mu.Unlock()
	s.input <- map[string]any{"event": map[string]any{"type": "down", "x": 1, "y": 1}}
	told(refused("The desktop stopped taking your input: broken pipe"))
	screen.until(t, func(d *desktop) bool { return !d.held })
	s.input <- map[string]any{"end": true}
	waitEnd(t, s)
	sessions.Wait()
	screen.mu.Lock()
	defer screen.mu.Unlock()
	if slices.Contains(screen.views, ViewApp) {
		t.Fatalf("the app's window showed while the person held the desktop: %v", screen.views)
	}
}

func TestOutputSymphonyHasNotTakenWaitsUpToAMegabyteTheOldestDroppedFirst(t *testing.T) {
	out := newOutbox()
	piece := bytes.Repeat([]byte("x"), 400<<10)
	for range 4 {
		out.print(piece)
	}
	out.print([]byte("newest"))
	out.mu.Lock()
	kept := out.printed
	out.mu.Unlock()
	if len(kept) != maxKept {
		t.Fatalf("%d bytes kept, not %d", len(kept), maxKept)
	}
	if !bytes.HasSuffix(kept, []byte("newest")) {
		t.Fatal("the newest output was not kept")
	}
}

func TestADesktopStateWithARefusalOrANoticeIsSentEvenWhenANewerOneCameBeforeTheSend(t *testing.T) {
	out := newOutbox()
	out.desktop(channel.SessionDesktop{Controlled: false})
	out.desktop(channel.SessionDesktop{Refusal: "this VM has no input helper"})
	out.desktop(channel.SessionDesktop{Controlled: true})
	out.desktop(channel.SessionDesktop{Controlled: true, Notice: "a note"})
	out.desktop(channel.SessionDesktop{Controlled: true})
	out.desktop(channel.SessionDesktop{Controlled: true, RunWaiting: true})
	frames, _ := out.take()
	var told []channel.SessionDesktop
	for _, frame := range frames {
		told = append(told, *frame.Desktop)
	}
	want := []channel.SessionDesktop{{Refusal: "this VM has no input helper"}, {Controlled: true, Notice: "a note"}, {Controlled: true, RunWaiting: true}}
	if !slices.Equal(told, want) {
		t.Fatalf("told %+v, not %+v", told, want)
	}
}

func TestAPictureTheDesktopCannotGiveIsToldToTheWindowUntilOneComes(t *testing.T) {
	s := newSymphony(t)
	screen := &desktop{changed: make(chan struct{}, 1), pictureErr: errors.New("Screen Recording is not granted")}
	sessions := s.sessions(false, screen)
	open(t, sessions, "watch")
	told := func(check func(channel.SessionDesktop) bool) {
		t.Helper()
		for deadline := time.Now().Add(5 * time.Second); !slices.ContainsFunc(s.desktopStates(), check); runtime.Gosched() {
			if time.Now().After(deadline) {
				t.Fatalf("the window was not told: %+v", s.desktopStates())
			}
		}
	}
	failed := "No picture of the desktop: Screen Recording is not granted"
	told(func(d channel.SessionDesktop) bool { return d.Notice == failed })
	// Told once, not at each picture; and still told with any other change of the desktop.
	time.Sleep(100 * time.Millisecond)
	screen.changed <- struct{}{}
	told(func(d channel.SessionDesktop) bool { return len(s.desktopStates()) >= 2 })
	for _, state := range s.desktopStates() {
		if state.Notice != failed {
			t.Fatalf("the failure was not kept: %+v", s.desktopStates())
		}
	}
	screen.mu.Lock()
	screen.pictureErr = nil
	screen.mu.Unlock()
	told(func(d channel.SessionDesktop) bool { return d.Notice == "" })
	s.input <- map[string]any{"end": true}
	waitEnd(t, s)
	sessions.Wait()
}
