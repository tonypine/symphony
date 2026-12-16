package uisession

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"slices"
	"strings"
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
// what still runs.
type PassEnder interface {
	AwaitPassEnd(ctx context.Context) (unchecked string, err error)
}

// passSessions are one pass's sessions: how many live (or wait for their launch), idle closed once
// none does, and the adapters they ran, asked at the pass's end.
type passSessions struct {
	live      int
	idle      chan struct{}
	processes []*endedProcess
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

// endOfPass waits until no session of pass lives, and answers why no one looked for what it left ("" when
// the host did) and what still runs now: an adapter whose Stop left something is stopped again.
func (s *Server) endOfPass(ctx context.Context, pass string) (unchecked string, left error) {
	s.mu.Lock()
	sessions := s.passes[pass]
	s.mu.Unlock()
	if sessions == nil {
		return "this agent holds no record of the pass (it started since)", nil
	}
	s.mu.Lock()
	idle := sessions.idle
	s.mu.Unlock()
	select {
	case <-idle:
	case <-ctx.Done():
		return "", fmt.Errorf("a session of the pass had not ended: %w", ctx.Err())
	}
	s.mu.Lock()
	processes := slices.Clone(sessions.processes)
	s.mu.Unlock()
	var reasons, still []string
	add := func(list []string, text string) []string {
		if text == "" || slices.Contains(list, text) {
			return list
		}
		return append(list, text)
	}
	for _, process := range processes {
		if process.left != nil {
			process.left = process.Stop()
		}
		if process.left != nil {
			still = add(still, process.left.Error())
		}
		if ender, ok := process.Process.(PassEnder); ok {
			why, err := ender.AwaitPassEnd(ctx)
			reasons = add(reasons, why)
			if err != nil {
				still = add(still, err.Error())
			}
		}
	}
	if len(still) > 0 {
		return "", errors.New(strings.Join(still, "\n"))
	}
	return strings.Join(reasons, "; "), nil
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
	// One end is asked at a time: an adapter is stopped again by one at most.
	s.ending.Lock()
	defer s.ending.Unlock()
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
	_ = json.NewEncoder(writer).Encode(answer)
}
