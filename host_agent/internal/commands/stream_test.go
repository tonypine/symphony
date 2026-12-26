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
	"sort"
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

func TestARefusedCommandIsHandledAgainAfterABackoffAndLaterCommandsOfItsRunWaitBehindIt(t *testing.T) {
	fake := &symphony{serve: func(n int, w http.ResponseWriter) bool {
		if n == 1 {
			// 7 and 9 are run-7's (a start, then a stop); 8 is another run's.
			_, _ = fmt.Fprint(w, event(7, "run.start")+"data: {not json\n\n"+event(8, "run.stop")+
				"data: {\"id\":9,\"type\":\"run.stop\",\"run_id\":\"run-7\"}\n\n")
		}
		return true
	}}
	refusals := 0
	var mu sync.Mutex
	handler := func(command Command) error {
		mu.Lock()
		defer mu.Unlock()
		if command.ID == 7 && refusals < 2 {
			refusals++
			return errors.New("the control socket did not answer")
		}
		return nil
	}
	logs, cancel, done := start(t, fake, handler)

	waitFor(t, func() bool { _, acks := fake.seen(); return len(acks) == 3 })
	cancel()
	<-done
	connections, acks := fake.seen()
	if fmt.Sprint(acks) != "[8 7 9]" || len(connections) != 1 {
		t.Fatalf("acks %v connections %q", acks, connections)
	}
	if !strings.Contains(logs.String(), "command 7 (run.start, run run-7) refused: the control socket did not answer; again in 1ms") ||
		!strings.Contains(logs.String(), "again in 2ms") || !strings.Contains(logs.String(), "unreadable command") {
		t.Fatalf("logs %q", logs.String())
	}
}

// An answer for a run whose runner does not listen yet is refused and tried again; the run's stop
// and removal never wait behind it.
func TestARefusedAnswerOrQuestionEndNeverHoldsItsRunsStopOrRemoval(t *testing.T) {
	fake := &symphony{serve: func(n int, w http.ResponseWriter) bool {
		if n == 1 {
			_, _ = fmt.Fprint(w,
				"data: {\"id\":1,\"type\":\"answer\",\"run_id\":\"run-7\"}\n\n"+
					"data: {\"id\":2,\"type\":\"question.ended\",\"run_id\":\"run-7\"}\n\n"+
					"data: {\"id\":3,\"type\":\"run.stop\",\"run_id\":\"run-7\"}\n\n"+
					"data: {\"id\":4,\"type\":\"run.remove\",\"run_id\":\"run-7\"}\n\n")
		}
		return true
	}}
	var mu sync.Mutex
	removed := false
	handler := func(command Command) error {
		mu.Lock()
		defer mu.Unlock()
		switch command.Type {
		case "run.remove":
			removed = true
		case "answer", "question.ended":
			// The runner never listens until the run is removed; then it is dropped.
			if !removed {
				return errors.New("the sandbox is stopped, its runner does not listen yet")
			}
		}
		return nil
	}
	_, cancel, done := start(t, fake, handler)

	waitFor(t, func() bool { _, acks := fake.seen(); return len(acks) == 4 })
	cancel()
	<-done
	// An answer is accepted only once the removal was handled, at the same moment as the removal's own
	// ack, so only the stop's place is fixed. Had the removal waited behind it, it would be declined.
	_, acks := fake.seen()
	order := fmt.Sprint(acks)
	sort.Strings(acks)
	if !strings.HasPrefix(order, "[3 ") || fmt.Sprint(acks) != "[1 2 3 4]" {
		t.Fatalf("the stop and removal waited behind the refused answer: acks %s", order)
	}
}

func TestACommandRefusedOverAndOverIsDeclinedSayingWhy(t *testing.T) {
	fake := &symphony{serve: func(n int, w http.ResponseWriter) bool {
		if n == 1 {
			_, _ = fmt.Fprint(w, event(7, "run.start"))
		}
		return true
	}}
	handler := &recorder{refuse: map[string]bool{"run.start": true}}
	logs, cancel, done := start(t, fake, handler.handle)

	waitFor(t, func() bool { _, acks := fake.seen(); return len(acks) == 1 })
	cancel()
	<-done
	want := fmt.Sprintf(`7/decline {"reason":"refused %d times, the last: no driver for it","permanent":false,"agent_started_at":"2026-12-08T10:00:00Z"}`, maxRefusals)
	if _, acks := fake.seen(); acks[0] != want {
		t.Fatalf("answers %q", acks)
	}
	if ids := handler.ids(); len(ids) != maxRefusals {
		t.Fatalf("handled %v", ids)
	}
	if !strings.Contains(logs.String(), "again in 4ms") {
		t.Fatalf("logs %q", logs.String())
	}
}

func TestARefusedCommandIsKeptAcrossAReconnection(t *testing.T) {
	fake := &symphony{serve: func(n int, w http.ResponseWriter) bool {
		if n == 1 {
			_, _ = fmt.Fprint(w, event(7, "answer"))
			return false
		}
		return true
	}}
	var mu sync.Mutex
	refused := false
	handler := func(command Command) error {
		mu.Lock()
		defer mu.Unlock()
		if !refused {
			refused = true
			return errors.New("docker did not answer")
		}
		return nil
	}
	_, cancel, done := start(t, fake, handler)

	waitFor(t, func() bool { _, acks := fake.seen(); return len(acks) == 1 })
	cancel()
	<-done
	connections, acks := fake.seen()
	if fmt.Sprint(acks) != "[7]" || len(connections) < 2 || connections[1] != "7" {
		t.Fatalf("acks %v connections %q", acks, connections)
	}
}

func TestConnectedIsToldOnceASessionHeardFromSymphony(t *testing.T) {
	fake := &symphony{serve: func(_ int, w http.ResponseWriter) bool {
		_, _ = fmt.Fprint(w, ": ping\n\n")
		return true
	}}
	server := httptest.NewServer(fake)
	t.Cleanup(server.Close)
	stream := New(server.URL+"/agent/", "agc_1.secret", log.New(io.Discard, "", 0))
	var mu sync.Mutex
	connected := 0
	stream.Connected = func() { mu.Lock(); defer mu.Unlock(); connected++ }
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- stream.Run(ctx, (&recorder{}).handle) }()
	waitFor(t, func() bool { mu.Lock(); defer mu.Unlock(); return connected == 1 })
	time.Sleep(20 * time.Millisecond)
	cancel()
	<-done
	if connected != 1 {
		t.Fatalf("connected %d times", connected)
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

func TestADeclineOfARunsStartNamesTheSetupStepItFailedIn(t *testing.T) {
	fake := &symphony{serve: func(_ int, w http.ResponseWriter) bool {
		_, _ = fmt.Fprint(w, event(8, "run.start"))
		return true
	}}
	handler := func(Command) error {
		return &Declined{Reason: "no space left on device", Step: "Pull the run image"}
	}
	_, cancel, done := start(t, fake, handler)

	waitFor(t, func() bool { _, acks := fake.seen(); return len(acks) == 1 })
	cancel()
	<-done
	want := `8/decline {"reason":"no space left on device","permanent":false,"agent_started_at":"2026-12-08T10:00:00Z","step":"Pull the run image"}`
	if _, acks := fake.seen(); acks[0] != want {
		t.Fatalf("answers %q", acks)
	}
}

func TestADeclineOfAFullHostSaysSo(t *testing.T) {
	fake := &symphony{serve: func(_ int, w http.ResponseWriter) bool {
		_, _ = fmt.Fprint(w, event(9, "run.start"))
		return true
	}}
	_, cancel, done := start(t, fake, func(Command) error { return &Declined{Reason: "no place left", Code: DeclinedFull} })

	waitFor(t, func() bool { _, acks := fake.seen(); return len(acks) == 1 })
	cancel()
	<-done
	want := `9/decline {"reason":"no place left","permanent":false,"agent_started_at":"2026-12-08T10:00:00Z","code":"full"}`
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
	if fmt.Sprint(acks) != "[5 5]" || len(connections) < 2 || connections[1] != "5" {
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

func TestMoveEndsTheSessionAndTheNextConnectsAtTheNewAddressResumingAfterTheLastCommand(t *testing.T) {
	old := &symphony{serve: func(_ int, w http.ResponseWriter) bool {
		_, _ = fmt.Fprint(w, event(5, "agent.address"))
		return true
	}}
	moved := &symphony{serve: func(_ int, w http.ResponseWriter) bool { return true }}
	oldServer, newServer := httptest.NewServer(old), httptest.NewServer(moved)
	t.Cleanup(oldServer.Close)
	t.Cleanup(newServer.Close)
	var logs bytes.Buffer
	stream := New(oldServer.URL+"/agent", "agc_1.secret", log.New(&logs, "", 0))
	// A long backoff: the move must not wait for it.
	stream.MinBackoff, stream.MaxBackoff = time.Hour, time.Hour
	stream.Answered = func(command Command, outcome error) {
		if command.Type == "agent.address" && outcome == nil {
			stream.Move(newServer.URL + "/agent/")
		}
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	handler := &recorder{}
	go func() { done <- stream.Run(ctx, handler.handle) }()
	waitFor(t, func() bool { connections, _ := moved.seen(); return len(connections) == 1 })
	cancel()
	<-done
	connections, _ := moved.seen()
	_, oldAcks := old.seen()
	if fmt.Sprint(connections) != "[5]" || fmt.Sprint(oldAcks) != "[5]" || fmt.Sprint(handler.ids()) != "[5]" {
		t.Fatalf("new connections %v, old acks %v, handled %v", connections, oldAcks, handler.ids())
	}
	if !strings.Contains(logs.String(), "moved to "+newServer.URL+"/agent") {
		t.Fatalf("logs %q", logs.String())
	}
}

// An answer whose runner takes longer to listen than maxRefusals refusals is never declined: it is
// handled again until the runner takes it, with no reconnect.
func TestAnAnswerRefusedPastTheLimitIsKeptUntilItsRunnerListens(t *testing.T) {
	fake := &symphony{serve: func(n int, w http.ResponseWriter) bool {
		if n == 1 {
			_, _ = fmt.Fprint(w, "data: {\"id\":1,\"type\":\"answer\",\"run_id\":\"run-7\"}\n\n")
		}
		return true
	}}
	var mu sync.Mutex
	refusals := 0
	handler := func(command Command) error {
		mu.Lock()
		defer mu.Unlock()
		if refusals < maxRefusals+3 {
			refusals++
			return errors.New("the sandbox is idle, its runner does not listen yet")
		}
		return nil
	}
	_, cancel, done := start(t, fake, handler)

	waitFor(t, func() bool { _, acks := fake.seen(); return len(acks) == 1 })
	cancel()
	<-done
	connections, acks := fake.seen()
	if acks[0] != "1" || len(connections) != 1 {
		t.Fatalf("acks %v connections %q", acks, connections)
	}
}

// Symphony writes to the stream every few seconds: one that brings nothing is a dead connection, which nothing else
// tells. The next opens another, resuming after the last command.
func TestAStreamThatFallsSilentIsReconnected(t *testing.T) {
	fake := &symphony{serve: func(_ int, w http.ResponseWriter) bool {
		_, _ = io.WriteString(w, event(3, "run.start"))
		return true
	}}
	server := httptest.NewServer(fake)
	t.Cleanup(server.Close)
	logs := &bytes.Buffer{}
	stream := New(server.URL+"/agent", "agc_1.secret", log.New(logs, "", 0))
	stream.MinBackoff, stream.SilentAfter = time.Millisecond, 50*time.Millisecond
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	handled := 0
	// A command that takes longer than the silence allowed is no silence of Symphony's.
	go func() {
		done <- stream.Run(ctx, func(Command) error { handled++; time.Sleep(150 * time.Millisecond); return nil })
	}()
	deadline := time.Now().Add(3 * time.Second)
	// The second connection opens once the command is handled, and its acknowledgement is posted beside it: both are
	// waited for, since stopping between the two would leave the command unacknowledged.
	for {
		if connections, acks := fake.seen(); len(connections) >= 2 && len(acks) >= 1 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("never reconnected")
		}
		time.Sleep(5 * time.Millisecond)
	}
	cancel()
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	connections, acks := fake.seen()
	if connections[1] != "3" || len(acks) != 1 || handled != 1 {
		t.Fatalf("connections = %v, acks = %v, handled %d", connections, acks, handled)
	}
	if !strings.Contains(logs.String(), "Symphony sent nothing on the command stream for 50ms: its connection is taken as lost") {
		t.Fatalf("log = %s", logs)
	}
}
