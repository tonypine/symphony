package uisession

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"slices"
	"strings"
	"sync"
	"time"
)

// EndPath is the request the runner ends a pass with, once it has closed the pass's sessions:
// POST EndPath {"pass_id": <pass>} waits until each has ended and what it held on the host is free,
// and answers one of three things, as it is at the call, asked once or again:
//
//	{"closed": true, "checked": true}                      each is closed, and the host looked
//	{"closed": false, "detail": <what still runs, and why>}
//	{"closed": true, "checked": false, "detail": <why>}    no one on the host looked: only the
//	                                                       adapter's own word says its app ended
const EndPath = "/run/ui-session/end"

// endWithin bounds the wait: an adapter's own end, its group's KILL and the desktop's sweep. The runner
// waits a little longer (SymphonyElixir.Runner.UiSessions, @end_timeout_ms).
var endWithin = 40 * time.Second

// PassEnder is a Process that holds something of the host's past its own end, its pass's (the
// desktop), or whose app runs where Stop does not look (an emulator that stays): AwaitPassEnd waits
// until that is free and answers why no one looked for what the pass left ("" when the host did), and
// what still runs. PassHold names what it waits for: a pass's adapters that hold the same are asked once.
type PassEnder interface {
	PassHold() string
	AwaitPassEnd(ctx context.Context) (unchecked string, err error)
}

// SessionMark is the variable every adapter is started with, a value of its own for each session. What the
// adapter starts inherits it, in whatever session or process group it puts itself (a browser, detached),
// so the session's end finds it by the mark, never by name. What must outlive the session (an emulator) is
// started without it.
const SessionMark = "SYMPHONY_UI_SESSION"

// passSessions are one pass's sessions: how many live (or wait for their launch), idle closed once
// none does, and the adapters they ran, asked at the pass's end.
type passSessions struct {
	live      int
	idle      chan struct{}
	processes []*endedProcess
	// told: the runner was answered how the pass ended. One it never asks about (a run cancelled, a
	// runner killed) is the host's to end and tell (EndUntold).
	told bool
}

// endedProcess is an adapter whose session ended, and what its last Stop could not end.
type endedProcess struct {
	Process
	left error
}

// startOfSession counts a session of pass in, and answers how to count it out, with its adapter (nil
// when none was launched) and what stopping it left.
func (s *Server) startOfSession(pass string) func(process Process, left error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.passes == nil {
		s.passes = map[string]*passSessions{}
	}
	sessions := s.passes[pass]
	if sessions == nil {
		sessions = &passSessions{}
		s.passes[pass] = sessions
	}
	if sessions.live == 0 {
		sessions.idle = make(chan struct{})
	}
	sessions.live++
	return func(process Process, left error) {
		s.mu.Lock()
		defer s.mu.Unlock()
		if process != nil {
			sessions.processes = append(sessions.processes, &endedProcess{Process: process, left: left})
		}
		sessions.live--
		if sessions.live == 0 {
			close(sessions.idle)
		}
	}
}

// passFindings is what the end of a pass has found so far.
type passFindings struct {
	mu        sync.Mutex
	unchecked []string
	// still is what runs, by what was asked: an adapter's own processes, or what it holds.
	still map[string]string
	order []string
	// asking is what is being looked at now.
	asking string
}

func (f *passFindings) ask(what string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.asking = what
}

func (f *passFindings) found(what, unchecked string, left error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.asking = ""
	if unchecked != "" && !slices.Contains(f.unchecked, unchecked) {
		f.unchecked = append(f.unchecked, unchecked)
	}
	if !slices.Contains(f.order, what) {
		f.order = append(f.order, what)
	}
	delete(f.still, what)
	if left != nil {
		f.still[what] = left.Error()
	}
}

// answer is what was found, with what the limit cut short when it passed.
func (f *passFindings) answer(cut error) (unchecked string, left error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	var still []string
	for _, what := range f.order {
		if text := f.still[what]; text != "" && !slices.Contains(still, text) {
			still = append(still, text)
		}
	}
	if cut != nil {
		asking := f.asking
		if asking == "" {
			asking = "what the pass left"
		}
		still = append(still, fmt.Sprintf("the host was still looking at %s: %v", asking, cut))
	}
	if len(still) > 0 {
		return "", errors.New(strings.Join(still, "\n"))
	}
	return strings.Join(f.unchecked, "; "), nil
}

// endOfPass waits until no session of pass lives, and answers why no one looked for what it left ("" when
// the host did) and what still runs now: an adapter whose Stop left something is stopped again, and each
// thing the pass's adapters hold is looked at once, however many sessions the pass had. Once ctx ends it
// answers what is known by then, and what it was looking at.
func (s *Server) endOfPass(ctx context.Context, pass string) (unchecked string, left error) {
	s.mu.Lock()
	sessions := s.passes[pass]
	var idle chan struct{}
	if sessions != nil {
		idle = sessions.idle
	}
	s.mu.Unlock()
	if sessions == nil {
		return "this agent holds no record of the pass (it started since)", nil
	}
	select {
	case <-idle:
	case <-ctx.Done():
		return "", fmt.Errorf("a session of the pass had not ended: %w", ctx.Err())
	}
	findings := &passFindings{still: map[string]string{}}
	looked := make(chan struct{})
	go func() {
		defer close(looked)
		// One end looks at a time: an adapter is stopped again by one at most.
		s.ending.Lock()
		defer s.ending.Unlock()
		s.lookAtPass(ctx, sessions, findings)
	}()
	select {
	case <-looked:
		return findings.answer(nil)
	case <-ctx.Done():
		return findings.answer(ctx.Err())
	}
}

func (s *Server) lookAtPass(ctx context.Context, sessions *passSessions, findings *passFindings) {
	s.mu.Lock()
	processes := slices.Clone(sessions.processes)
	s.mu.Unlock()
	asked := map[string]bool{}
	var enders []PassEnder
	for at, process := range processes {
		if process.left != nil {
			findings.found(fmt.Sprintf("adapter %d", at), "", process.left)
		}
		if ender, ok := process.Process.(PassEnder); ok && !asked[ender.PassHold()] {
			asked[ender.PassHold()] = true
			enders = append(enders, ender)
		}
	}
	for _, ender := range enders {
		if ctx.Err() != nil {
			return
		}
		findings.ask(ender.PassHold())
		unchecked, err := ender.AwaitPassEnd(ctx)
		findings.found(ender.PassHold(), unchecked, err)
	}
	for at, process := range processes {
		if process.left == nil {
			continue
		}
		if ctx.Err() != nil {
			return
		}
		process.left = process.Stop()
		findings.found(fmt.Sprintf("adapter %d", at), "", process.left)
	}
}

func (s *Server) serveEnd(writer http.ResponseWriter, request *http.Request) {
	if request.Method != http.MethodPost {
		http.Error(writer, "a pass is ended with POST", http.StatusMethodNotAllowed)
		return
	}
	var asked struct {
		PassID string `json:"pass_id"`
	}
	if err := json.NewDecoder(io.LimitReader(request.Body, maxRequestBytes)).Decode(&asked); err != nil {
		http.Error(writer, "the request is not JSON: "+err.Error(), http.StatusBadRequest)
		return
	}
	if !passName.MatchString(asked.PassID) {
		http.Error(writer, fmt.Sprintf("pass_id %q is not a pass's name", asked.PassID), http.StatusBadRequest)
		return
	}
	ctx, cancel := context.WithTimeout(request.Context(), endWithin)
	defer cancel()
	unchecked, left := s.endOfPass(ctx, asked.PassID)
	answer := map[string]any{"closed": left == nil, "checked": left == nil && unchecked == ""}
	switch {
	case left != nil:
		answer["detail"] = left.Error()
		s.logf("ui session: pass %s is not closed: %v", asked.PassID, left)
	case unchecked != "":
		answer["detail"] = unchecked
		s.logf("ui session: pass %s is closed by its adapters' word alone: %s", asked.PassID, unchecked)
	}
	writer.Header().Set("Content-Type", "application/json")
	if json.NewEncoder(writer).Encode(answer) == nil && request.Context().Err() == nil {
		s.mu.Lock()
		defer s.mu.Unlock()
		if sessions := s.passes[asked.PassID]; sessions != nil {
			sessions.told = true
		}
	}
}

// UntoldEnd is how a pass ended that no runner asked about: Left is what still runs, else Unchecked why
// no one looked; neither when it is closed and checked.
type UntoldEnd struct {
	Pass      string
	Unchecked string
	Left      error
}

// EndUntold ends, once the runner is gone, every pass it was not answered about, as serveEnd does: it
// waits until each one's sessions, whose connections went with the runner, have ended, and looks at what
// they left now. Each is told to ended, a pass with something left again every `every` until it has none.
func (s *Server) EndUntold(every time.Duration, ended func(UntoldEnd)) {
	s.mu.Lock()
	var passes []string
	for pass, sessions := range s.passes {
		if !sessions.told {
			sessions.told = true
			passes = append(passes, pass)
		}
	}
	s.mu.Unlock()
	slices.Sort(passes)
	for _, pass := range passes {
		for {
			ctx, cancel := context.WithTimeout(context.Background(), endWithin)
			unchecked, left := s.endOfPass(ctx, pass)
			cancel()
			s.logf("ui session: pass %s, its runner gone, ended by the host: unchecked %q, left %v", pass, unchecked, left)
			ended(UntoldEnd{Pass: pass, Unchecked: unchecked, Left: left})
			if left == nil {
				break
			}
			time.Sleep(every)
		}
	}
}

// NewSessionMark is a value of SessionMark for a new session.
func NewSessionMark() string {
	mark := make([]byte, 16)
	_, _ = rand.Read(mark)
	return hex.EncodeToString(mark)
}
