package commands

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

// symphony is a fake command stream: each connection serves the commands its script gives for
// the Last-Event-ID it came with, then drops or stays open; it keeps the acks.
type symphony struct {
	mu          sync.Mutex
	connections []string // the Last-Event-ID of each connection
	acks        []string
	ackStatus   int
	// serve writes connection n's events; true keeps the connection open until the client goes.
	serve func(n int, w http.ResponseWriter) bool
}

func (s *symphony) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Header.Get("Authorization") != "Bearer agc_1.secret" {
		w.WriteHeader(http.StatusUnauthorized)
		return
	}
	if r.Method == http.MethodPost && strings.HasPrefix(r.URL.Path, "/agent/commands/") {
		s.mu.Lock()
		defer s.mu.Unlock()
		answer := strings.TrimSuffix(strings.TrimPrefix(r.URL.Path, "/agent/commands/"), "/ack")
		if strings.HasSuffix(answer, "/decline") {
			body, _ := io.ReadAll(r.Body)
			answer += " " + string(body)
		}
		s.acks = append(s.acks, answer)
		if s.ackStatus != 0 {
			status := s.ackStatus
			s.ackStatus = 0
			w.WriteHeader(status)
			return
		}
		_, _ = w.Write([]byte(`{}`))
		return
	}
	if r.URL.Path != "/agent/commands" || r.Header.Get("Accept") != "text/event-stream" {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	s.mu.Lock()
	s.connections = append(s.connections, r.Header.Get("Last-Event-ID"))
	n := len(s.connections)
	s.mu.Unlock()
	w.Header().Set("Content-Type", "text/event-stream")
	w.WriteHeader(http.StatusOK)
	if s.serve(n, w) {
		w.(http.Flusher).Flush()
		<-r.Context().Done()
	}
}

func (s *symphony) seen() ([]string, []string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]string(nil), s.connections...), append([]string(nil), s.acks...)
}

func event(id int, kind string) string {
	return fmt.Sprintf("id: %d\ndata: {\"id\":%d,\"type\":%q,\"run_id\":\"run-%d\"}\n\n", id, id, kind, id)
}

func start(t *testing.T, fake *symphony, handler func(Command) error) (*bytes.Buffer, context.CancelFunc, chan error) {
	t.Helper()
	server := httptest.NewServer(fake)
	t.Cleanup(server.Close)
	var logs bytes.Buffer
	stream := New(server.URL+"/agent/", "agc_1.secret", log.New(&logs, "", 0))
	stream.MinBackoff, stream.MaxBackoff = time.Millisecond, 4*time.Millisecond
	stream.AgentStartedAt = "2026-12-08T10:00:00Z"
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- stream.Run(ctx, handler) }()
	return &logs, cancel, done
}

func waitFor(t *testing.T, condition func() bool) {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for !condition() {
		if time.Now().After(deadline) {
			t.Fatal("condition never held")
		}
		time.Sleep(2 * time.Millisecond)
	}
}

// recorder is a handler that keeps what it was handed.
type recorder struct {
	mu      sync.Mutex
	handled []Command
	refuse  map[string]bool
	decline map[string]string
	// declinePermanently are the types declined permanently, with why.
	declinePermanently map[string]string
}

func (r *recorder) handle(command Command) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.handled = append(r.handled, command)
	if r.refuse[command.Type] {
		return errors.New("no driver for it")
	}
	if why, ok := r.decline[command.Type]; ok {
		return Decline(why)
	}
	if why, ok := r.declinePermanently[command.Type]; ok {
		return DeclinePermanently(why)
	}
	return nil
}

func (r *recorder) ids() []int64 {
	r.mu.Lock()
	defer r.mu.Unlock()
	var ids []int64
	for _, command := range r.handled {
		ids = append(ids, command.ID)
	}
	return ids
}

func TestADroppedStreamResumesFromTheLastEventAndEachCommandIsHandledOnce(t *testing.T) {
	fake := &symphony{serve: func(n int, w http.ResponseWriter) bool {
		switch n {
		case 1:
			// A keep-alive, then two commands, the second's data over two lines; then the stream drops.
			_, _ = fmt.Fprint(w, ": ping\n\n"+event(101, "run.start")+"id: 102\ndata: {\"id\":102,\"type\":\"answer\",\n"+
				"data: \"run_id\":\"run-1\",\"question_id\":\"q-1\"}\n\n")
			return false
		default:
			// Symphony sends again one the agent already handled; the agent skips it.
			_, _ = fmt.Fprint(w, event(102, "answer")+event(103, "run.stop"))
			return true
		}
	}}
	handler := &recorder{}
	_, cancel, done := start(t, fake, handler.handle)

	waitFor(t, func() bool { return len(handler.ids()) == 3 })
	waitFor(t, func() bool { _, acks := fake.seen(); return len(acks) == 3 })
	cancel()
	if err := <-done; err != nil {
		t.Fatal(err)
	}

	connections, acks := fake.seen()
	if connections[0] != "" || connections[1] != "102" {
		t.Fatalf("Last-Event-IDs = %q", connections)
	}
	if ids := handler.ids(); fmt.Sprint(ids) != "[101 102 103]" {
		t.Fatalf("handled %v", ids)
	}
	if fmt.Sprint(acks) != "[101 102 103]" {
		t.Fatalf("acks %v", acks)
	}
	answer := handler.handled[1]
	if answer.Type != "answer" || answer.RunID != "run-1" || !strings.Contains(string(answer.Data), `"question_id":"q-1"`) {
		t.Fatalf("answer = %+v (%s)", answer, answer.Data)
	}
}

func TestARefusedCommandIsLoggedAndNotAcked(t *testing.T) {
	fake := &symphony{serve: func(n int, w http.ResponseWriter) bool {
		if n == 1 {
			_, _ = fmt.Fprint(w, event(7, "run.start")+"data: {not json\n\n"+event(8, "run.stop"))
		}
		return true
	}}
	handler := &recorder{refuse: map[string]bool{"run.start": true}}
	logs, cancel, done := start(t, fake, handler.handle)

	waitFor(t, func() bool { _, acks := fake.seen(); return len(acks) == 1 })
	cancel()
	<-done
	if _, acks := fake.seen(); fmt.Sprint(acks) != "[8]" {
		t.Fatalf("acks %v", acks)
	}
	if !strings.Contains(logs.String(), "command 7 (run.start, run run-7) refused: no driver for it") || !strings.Contains(logs.String(), "unreadable command") {
		t.Fatalf("logs %q", logs.String())
	}
}

func TestADeclinedCommandIsAnsweredWithItsReasonOnceEvenWhenTheAnswerFailsFirst(t *testing.T) {
	fake := &symphony{ackStatus: http.StatusBadGateway, serve: func(_ int, w http.ResponseWriter) bool {
		_, _ = fmt.Fprint(w, event(6, "run.steer"))
		return true
	}}
	handler := &recorder{decline: map[string]string{"run.steer": "no runner of the run on this host"}}
	_, cancel, done := start(t, fake, handler.handle)

	waitFor(t, func() bool { _, acks := fake.seen(); return len(acks) == 2 })
	cancel()
	<-done
	want := `6/decline {"reason":"no runner of the run on this host","permanent":false,"agent_started_at":"2026-12-08T10:00:00Z"}`
	if _, acks := fake.seen(); acks[0] != want || acks[1] != want {
		t.Fatalf("answers %q", acks)
	}
	if ids := handler.ids(); fmt.Sprint(ids) != "[6]" {
		t.Fatalf("handled %v", ids)
	}
}

func TestAPermanentDeclineSaysSo(t *testing.T) {
	fake := &symphony{serve: func(_ int, w http.ResponseWriter) bool {
		_, _ = fmt.Fprint(w, event(7, "run.start"))
		return true
	}}
	handler := &recorder{declinePermanently: map[string]string{"run.start": "this host has no runner cache"}}
	_, cancel, done := start(t, fake, handler.handle)

	waitFor(t, func() bool { _, acks := fake.seen(); return len(acks) == 1 })
	cancel()
	<-done
	want := `7/decline {"reason":"this host has no runner cache","permanent":true,"agent_started_at":"2026-12-08T10:00:00Z"}`
	if _, acks := fake.seen(); acks[0] != want {
		t.Fatalf("answers %q", acks)
	}
}

func TestAFailedAckReconnectsAndAcksAgainWithoutHandlingTwice(t *testing.T) {
	fake := &symphony{ackStatus: http.StatusBadGateway, serve: func(_ int, w http.ResponseWriter) bool {
		_, _ = fmt.Fprint(w, event(5, "run.remove"))
		return true
	}}
	handler := &recorder{}
	logs, cancel, done := start(t, fake, handler.handle)

	waitFor(t, func() bool { _, acks := fake.seen(); return len(acks) == 2 })
	cancel()
	<-done
	connections, acks := fake.seen()
	if fmt.Sprint(acks) != "[5 5]" || len(connections) < 2 || connections[1] != "" {
		t.Fatalf("acks %v connections %q", acks, connections)
	}
	if ids := handler.ids(); fmt.Sprint(ids) != "[5]" {
		t.Fatalf("handled %v", ids)
	}
	if !strings.Contains(logs.String(), "answer 5: POST /commands/5/ack: 502") {
		t.Fatalf("logs %q", logs.String())
	}
}

func TestAnAckSymphonyNoLongerHoldsCountsAsDone(t *testing.T) {
	fake := &symphony{ackStatus: http.StatusNotFound, serve: func(n int, w http.ResponseWriter) bool {
		_, _ = fmt.Fprint(w, event(9, "run.stop"))
		return true
	}}
	handler := &recorder{}
	_, cancel, done := start(t, fake, handler.handle)
	waitFor(t, func() bool { return len(handler.ids()) == 1 })
	waitFor(t, func() bool { _, acks := fake.seen(); return len(acks) == 1 })
	time.Sleep(20 * time.Millisecond)
	cancel()
	<-done
	if connections, acks := fake.seen(); len(connections) != 1 || len(acks) != 1 {
		t.Fatalf("connections %q acks %v", connections, acks)
	}
}

func TestARefusedCredentialOrAnUnreachableSymphonyIsRetriedWithBackoff(t *testing.T) {
	fake := &symphony{serve: func(int, http.ResponseWriter) bool { return false }}
	server := httptest.NewServer(fake)
	defer server.Close()
	var logs bytes.Buffer
	stream := New(server.URL+"/agent", "agc_1.wrong", log.New(&logs, "", 0))
	stream.MinBackoff, stream.MaxBackoff = time.Millisecond, 2*time.Millisecond
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Millisecond)
	defer cancel()
	if err := stream.Run(ctx, (&recorder{}).handle); err != nil {
		t.Fatal(err)
	}
	if strings.Count(logs.String(), "GET /commands: 401") < 2 || strings.Contains(logs.String(), "agc_1.wrong") {
		t.Fatalf("logs %q", logs.String())
	}

	unreachable := New("http://127.0.0.1:1/agent", "agc_1.secret", log.New(&logs, "", 0))
	ctx, cancel = context.WithTimeout(context.Background(), 10*time.Millisecond)
	defer cancel()
	if err := unreachable.Run(ctx, (&recorder{}).handle); err != nil {
		t.Fatal(err)
	}
	if unreachable.MinBackoff != time.Second || unreachable.MaxBackoff != 30*time.Second {
		t.Fatalf("backoff %s..%s", unreachable.MinBackoff, unreachable.MaxBackoff)
	}
}

func TestAnsweredIsToldOfEachCommandOnceSymphonyHasTheAnswer(t *testing.T) {
	fake := &symphony{serve: func(_ int, w http.ResponseWriter) bool {
		_, _ = fmt.Fprint(w, event(8, "agent.update"), event(9, "run.steer"))
		return true
	}}
	server := httptest.NewServer(fake)
	t.Cleanup(server.Close)
	stream := New(server.URL+"/agent/", "agc_1.secret", log.New(io.Discard, "", 0))
	var mu sync.Mutex
	var answered []string
	stream.Answered = func(command Command, outcome error) {
		mu.Lock()
		defer mu.Unlock()
		_, acks := fake.seen()
		answered = append(answered, fmt.Sprintf("%d %v after %d answers", command.ID, outcome != nil, len(acks)))
	}
	handler := &recorder{decline: map[string]string{"run.steer": "no runner"}}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- stream.Run(ctx, handler.handle) }()
	waitFor(t, func() bool { mu.Lock(); defer mu.Unlock(); return len(answered) == 2 })
	cancel()
	<-done
	if fmt.Sprint(answered) != "[8 false after 1 answers 9 true after 2 answers]" {
		t.Fatalf("answered %v", answered)
	}
}
