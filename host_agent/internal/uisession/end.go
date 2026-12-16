package uisession

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"time"
)

// EndPath is the request the runner ends a pass with, once it has closed the pass's sessions:
// POST EndPath {"pass_id": <pass>} waits until each has ended and what it held on the host is free,
// and answers {"closed": true, "checked": <whether the host looked for what the pass left>}, or
// {"closed": false, "detail": <what still runs, and why>}. A host that does not look (a web or Android
// session, a desktop whose user is a person's) has only the adapter's own word that its app ended.
const EndPath = "/run/ui-session/end"

// endWithin bounds the wait: an adapter's own end, its group's KILL and the desktop's sweep.
var endWithin = 40 * time.Second

// PassEnder is a Launcher whose passes hold something of the host's past their sessions (the
// desktop): AwaitPassEnd waits until pass has given it back, and answers whether the host looked for
// what the pass left, and what still holds it.
type PassEnder interface {
	AwaitPassEnd(ctx context.Context, pass string) (checked bool, err error)
}

// passSessions are one pass's sessions: how many live (or wait for their launch), idle closed once
// none does, and what the ended ones left running.
type passSessions struct {
	live int
	idle chan struct{}
	left []error
}

// startOfSession counts a session of pass in, and answers how to count it out, with what it left.
func (s *Server) startOfSession(pass string) func(left error) {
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
	return func(left error) {
		s.mu.Lock()
		defer s.mu.Unlock()
		if left != nil {
			sessions.left = append(sessions.left, left)
		}
		sessions.live--
		if sessions.live > 0 {
			return
		}
		close(sessions.idle)
		// What a session left is kept for the pass's end; nothing else is.
		if len(sessions.left) == 0 {
			delete(s.passes, pass)
		}
	}
}

// awaitSessions waits until no session of pass lives, and answers what they left running.
func (s *Server) awaitSessions(ctx context.Context, pass string) error {
	s.mu.Lock()
	sessions := s.passes[pass]
	s.mu.Unlock()
	if sessions == nil {
		return nil
	}
	select {
	case <-sessions.idle:
	case <-ctx.Done():
		return fmt.Errorf("a session of the pass had not ended: %w", ctx.Err())
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.passes[pass] == sessions {
		delete(s.passes, pass)
	}
	return errors.Join(sessions.left...)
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
	left := s.awaitSessions(ctx, asked.PassID)
	checked := false
	if ender, ok := s.Launcher.(PassEnder); ok {
		var held error
		checked, held = ender.AwaitPassEnd(ctx, asked.PassID)
		left = errors.Join(left, held)
	}
	answer := map[string]any{"closed": left == nil, "checked": checked}
	if left != nil {
		answer["detail"] = left.Error()
		s.logf("ui session: pass %s is not closed: %v", asked.PassID, left)
	}
	writer.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(writer).Encode(answer)
}
