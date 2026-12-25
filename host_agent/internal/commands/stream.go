// Package commands is the agent's side of the host's command stream on Symphony's agent channel:
// GET /agent/commands, a server-sent events stream of what Symphony sends the runs placed on this
// host (run.start, run.stop, run.remove, run.steer, answer), a machine's host VM (vm.restart,
// vm.recreate, vm.reconfigure) and the agent itself (agent.update, agent.address), POST /agent/commands/<id>/ack once a
// command was accepted, and POST /agent/commands/<id>/decline with the reason once the handler
// declined it (Decline: no runner on the host will take it), whether the decline is permanent
// (DeclinePermanently: the command cannot succeed on this host until a person acts), and when the
// declining agent started (AgentStartedAt), on which Symphony keys a permanent decline.
//
// The stream is held open and reconnected with backoff when it drops, resuming with
// Last-Event-ID after the last command the agent took. The agent keeps each command it took until
// Symphony has its answer: one handled but whose ack or decline failed is answered again on the
// next connection without being handled twice. A command the handler refuses (any other error, a
// failure that may pass) is logged and handled again after a backoff, on this connection or the
// next; after maxRefusals it is declined, saying why. A later command of the same run (or, for the
// host's own commands, of the host) waits behind it, so a run's commands are carried out in the
// order they were sent; other runs' go on. A refused answer or question.ended holds nothing
// (passedWhileRefused): it waits for a runner that listens, and its run's stop never waits on it.
package commands

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Command is one command Symphony sent: its id, type and run, and the whole command as it came
// (Data), from which a driver reads the fields its type carries (a run's spec, a question's answer).
type Command struct {
	ID    int64           `json:"id"`
	Type  string          `json:"type"`
	RunID string          `json:"run_id"`
	Data  json.RawMessage `json:"-"`
}

// Stream is one host's command stream on the channel rooted at BaseURL (".../agent").
type Stream struct {
	BaseURL    string
	Credential string
	// HTTP holds the stream open: it has no timeout. Acks have their own (ackTimeout).
	HTTP *http.Client
	// SilentAfter is how long the stream may bring nothing before its connection is taken as lost and another opened (a
	// minute when zero): Symphony writes to it every 15 seconds.
	SilentAfter time.Duration
	// MinBackoff is the wait before reconnecting, doubled after each failed connection up to MaxBackoff.
	MinBackoff time.Duration
	MaxBackoff time.Duration
	Log        *log.Logger
	// AgentStartedAt is when the agent started (RFC 3339), sent with every decline: a permanent
	// one lasts until an agent that started at another time reports.
	AgentStartedAt string
	// Answered, when set, is told of each command Symphony took the answer to: the command and what
	// the handler said of it (nil when accepted, else a *Declined). An agent that installed its update
	// exits there, once Symphony knows.
	Answered func(command Command, outcome error)

	// Connected, when set, is told each time a session heard from Symphony: its first keep-alive or
	// command after Symphony answered the connection.
	Connected func()

	// lastEventID is the last command the agent took from the stream; queue the ones taken that
	// Symphony does not have the answer to yet, in the order they came.
	lastEventID int64
	queue       []*queuedCommand

	// mu guards BaseURL once the stream runs, and endSession, which ends the session held open
	// (Move).
	mu         sync.Mutex
	endSession context.CancelFunc
}

// Move roots the stream at baseURL: the session held open ends, and the next connects there,
// resuming after the last command the agent took.
func (s *Stream) Move(baseURL string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.BaseURL = strings.TrimRight(baseURL, "/")
	if s.endSession != nil {
		s.endSession()
	}
}

func (s *Stream) base() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.BaseURL
}

// queuedCommand is a command taken from the stream that Symphony does not have the answer to yet:
// not handled yet, refused (refusals times, due again at due), or handled (outcome) with an answer
// that failed.
type queuedCommand struct {
	command  Command
	refusals int
	due      time.Time
	handled  bool
	outcome  error
}

// passedWhileRefused are the commands that, while refused, do not hold their run's later commands
// and are never declined: an answer or a question's end waits for a runner that listens, however
// long its sandbox takes to start, and a run.stop or run.remove of the same run must not wait
// behind it (each is handled again on its own backoff, and dropped once its run is gone).
var passedWhileRefused = map[string]bool{"answer": true, "question.ended": true}

// maxRefusals is how many times a command is refused before it is declined: one the handler keeps
// refusing (an unknown type, a runner that never answers its control socket) does not wait forever.
const maxRefusals = 12

// Declined is a handler's answer to a command no runner on the host will take: Symphony is told
// why, and does not send the command again. Permanent says the same command cannot succeed on this
// host until a person acts (the agent restarted with another setup, or Symphony on another build);
// a decline that is not may succeed when sent again. Step, when set, is the setup step of a run's
// start the decline came in (a run.start's), which Symphony shows as the step that failed.
type Declined struct {
	Reason    string
	Permanent bool
	Step      string
	// Code says which decline it is where Symphony acts on it: DeclinedFull.
	Code string
}

// DeclinedFull is the Code of a run's start declined because the host has no place left for it: Symphony places the run
// again.
const DeclinedFull = "full"

func (d *Declined) Error() string { return "declined: " + d.Reason }

// Decline is the handler's answer to a command it declines, saying why.
func Decline(reason string) error { return &Declined{Reason: reason} }

// DeclinePermanently is the handler's answer to a command it declines that cannot succeed on this
// host until a person acts, saying why.
func DeclinePermanently(reason string) error { return &Declined{Reason: reason, Permanent: true} }

const ackTimeout = 30 * time.Second

// silentAfter is Stream.SilentAfter's default: four of Symphony's keep-alives.
const silentAfter = time.Minute

// declineBody is what POST /agent/commands/<id>/decline carries.
type declineBody struct {
	Reason         string `json:"reason"`
	Permanent      bool   `json:"permanent"`
	AgentStartedAt string `json:"agent_started_at,omitempty"`
	Step           string `json:"step,omitempty"`
	Code           string `json:"code,omitempty"`
}

// New is the command stream of the channel at baseURL, reconnecting after 1 s, then up to 30 s.
func New(baseURL, credential string, logger *log.Logger) *Stream {
	return &Stream{
		BaseURL:    strings.TrimRight(baseURL, "/"),
		Credential: credential,
		HTTP:       &http.Client{},
		MinBackoff: time.Second,
		MaxBackoff: 30 * time.Second,
		Log:        logger,
	}
}

var errStreamEnded = errors.New("the stream ended")

// Run hands each command to handler, in order per run, until it accepts or declines it, and
// answers Symphony once for each, until ctx ends.
func (s *Stream) Run(ctx context.Context, handler func(Command) error) error {
	backoff := s.MinBackoff
	for {
		connected, err := s.session(ctx, handler)
		if ctx.Err() != nil {
			return nil
		}
		if errors.Is(err, context.Canceled) {
			// Moved (Move): the next session connects at the new address at once.
			s.Log.Printf("command stream: moved to %s", s.base())
			backoff = s.MinBackoff
			continue
		}
		if connected {
			backoff = s.MinBackoff
		}
		s.Log.Printf("command stream: %v; again in %s", err, backoff)
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(backoff):
		}
		if !connected {
			backoff = min(backoff*2, s.MaxBackoff)
		}
	}
}

// session holds one connection until it drops: whether Symphony answered it, and why it ended.
func (s *Stream) session(ctx context.Context, handler func(Command) error) (bool, error) {
	ctx, end := context.WithCancelCause(ctx)
	defer end(nil)
	silence := s.watchSilence(end)
	defer silence.timer.Stop()
	s.mu.Lock()
	s.endSession = func() { end(nil) }
	base := s.BaseURL
	s.mu.Unlock()
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, base+"/commands", nil)
	if err != nil {
		return false, err
	}
	request.Header.Set("Accept", "text/event-stream")
	request.Header.Set("Authorization", "Bearer "+s.Credential)
	if s.lastEventID > 0 {
		request.Header.Set("Last-Event-ID", strconv.FormatInt(s.lastEventID, 10))
	}
	response, err := s.HTTP.Do(request)
	if err != nil {
		return false, whySessionFailed(ctx, err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return false, fmt.Errorf("GET /commands: %d", response.StatusCode)
	}
	events := make(chan streamEvent)
	go readEvents(ctx, response.Body, silence, events)
	// The commands kept from an earlier session (refused, or whose answer failed) are tried again
	// at once.
	retry := time.NewTimer(0)
	defer retry.Stop()
	heard := false
	for {
		select {
		case <-ctx.Done():
			return true, context.Cause(ctx)
		case event := <-events:
			if event.err != nil {
				return true, event.err
			}
			if !heard {
				heard = true
				if s.Connected != nil {
					s.Connected()
				}
			}
			if event.data != "" {
				s.keep(event.data)
			}
		case <-retry.C:
		}
		next, err := s.carryOut(ctx, handler)
		if err != nil {
			return true, err
		}
		retry.Stop()
		select {
		case <-retry.C:
		default:
		}
		if !next.IsZero() {
			retry.Reset(time.Until(next))
		}
	}
}

// streamEvent is one event read from the stream: a command's data, a keep-alive (no data), or
// why the stream ended.
type streamEvent struct {
	data string
	err  error
}

// silence ends a session that Symphony wrote nothing to for a while. Only the wait for Symphony counts: the time the
// agent takes over a command it was sent does not.
type silence struct {
	timer *time.Timer
	after time.Duration
}

// watchSilence starts to wait for Symphony: once it said nothing for SilentAfter, end is told why the session ends.
func (s *Stream) watchSilence(end context.CancelCauseFunc) *silence {
	after := s.SilentAfter
	if after <= 0 {
		after = silentAfter
	}
	return &silence{after: after, timer: time.AfterFunc(after, func() {
		end(fmt.Errorf("Symphony sent nothing on the command stream for %s: its connection is taken as lost", after))
	})}
}

// whySessionFailed is why the session of ctx was ended, when that is what err came of; else err.
func whySessionFailed(ctx context.Context, err error) error {
	if cause := context.Cause(ctx); cause != nil {
		return cause
	}
	return err
}

// readEvents reads the stream's events until it ends, falls silent, or ctx ends.
func readEvents(ctx context.Context, body io.Reader, silence *silence, events chan<- streamEvent) {
	send := func(event streamEvent) bool {
		select {
		case events <- event:
			return true
		case <-ctx.Done():
			return false
		}
	}
	reader := bufio.NewReader(body)
	var data []string
	for {
		silence.timer.Reset(silence.after)
		line, err := reader.ReadString('\n')
		silence.timer.Stop()
		if errors.Is(err, io.EOF) {
			send(streamEvent{err: errStreamEnded})
			return
		}
		if err != nil {
			send(streamEvent{err: whySessionFailed(ctx, err)})
			return
		}
		line = strings.TrimRight(line, "\r\n")
		if line == "" {
			if !send(streamEvent{data: strings.Join(data, "\n")}) {
				return
			}
			data = nil
			continue
		}
		// A comment (": ping") keeps the connection open; only data carries a command, whose own
		// id is the event's.
		if field, value, _ := strings.Cut(line, ":"); field == "data" {
			data = append(data, strings.TrimPrefix(value, " "))
		}
	}
}

// keep queues a command Symphony sent, unless the agent has it already.
func (s *Stream) keep(data string) {
	var command Command
	if err := json.Unmarshal([]byte(data), &command); err != nil {
		s.Log.Printf("command stream: unreadable command: %v", err)
		return
	}
	command.Data = json.RawMessage(data)
	if command.ID <= s.lastEventID {
		return
	}
	s.lastEventID = command.ID
	s.queue = append(s.queue, &queuedCommand{command: command})
}

// carryOut hands the queued commands that are due to handler, and answers Symphony for each one
// handled: in order, a command waiting behind an earlier one of the same run (or, for the host's
// own, of the host) until that one was answered. It returns when the next queued command is due
// (zero when none waits), or why an answer failed.
func (s *Stream) carryOut(ctx context.Context, handler func(Command) error) (time.Time, error) {
	now := time.Now()
	var next time.Time
	dueAt := func(due time.Time) {
		if next.IsZero() || due.Before(next) {
			next = due
		}
	}
	waiting := map[string]bool{}
	kept := s.queue[:0]
	var failed error
	for _, queued := range s.queue {
		key := queued.command.RunID
		holds := true
		switch {
		case failed != nil || waiting[key]:
		case queued.due.After(now):
			dueAt(queued.due)
			holds = !passedWhileRefused[queued.command.Type]
		default:
			err := s.carryOutOne(ctx, queued, handler)
			if err == nil {
				continue
			}
			if queued.handled {
				failed = err
			} else {
				dueAt(queued.due)
				holds = !passedWhileRefused[queued.command.Type]
			}
		}
		if holds {
			waiting[key] = true
		}
		kept = append(kept, queued)
	}
	clear(s.queue[len(kept):])
	s.queue = kept
	return next, failed
}

// carryOutOne hands one queued command to handler, unless it was handled already, and answers
// Symphony: nil once answered. A refusal keeps it queued, due again after a backoff that doubles
// up to MaxBackoff; after maxRefusals it is declined, except an answer or a question's end
// (passedWhileRefused), which is kept until its runner listens or the agent drops it (its run gone
// or replaced): Symphony would only send it again at the next connect. An answer that failed keeps it queued as
// handled, answered again without being handled twice.
func (s *Stream) carryOutOne(ctx context.Context, queued *queuedCommand, handler func(Command) error) error {
	command := queued.command
	if !queued.handled {
		err := handler(command)
		var declined *Declined
		if err != nil && !errors.As(err, &declined) {
			queued.refusals++
			if queued.refusals < maxRefusals || passedWhileRefused[command.Type] {
				wait := s.refusalBackoff(queued.refusals)
				queued.due = time.Now().Add(wait)
				s.Log.Printf("command %d (%s, run %s) refused: %v; again in %s", command.ID, command.Type, command.RunID, err, wait)
				return err
			}
			s.Log.Printf("command %d (%s, run %s) refused %d times, declined: %v", command.ID, command.Type, command.RunID, queued.refusals, err)
			err = Decline(fmt.Sprintf("refused %d times, the last: %v", queued.refusals, err))
		}
		queued.handled, queued.outcome = true, err
	}
	if err := s.answer(ctx, command.ID, queued.outcome); err != nil {
		return fmt.Errorf("answer %d: %w", command.ID, err)
	}
	if s.Answered != nil {
		s.Answered(command, queued.outcome)
	}
	return nil
}

// refusalBackoff is the wait before a command refused refusals times is handled again.
func (s *Stream) refusalBackoff(refusals int) time.Duration {
	wait := s.MinBackoff
	for range refusals - 1 {
		if wait >= s.MaxBackoff {
			break
		}
		wait *= 2
	}
	return min(wait, s.MaxBackoff)
}

// answer tells Symphony the command was accepted (a nil outcome) or declined, and why. One
// Symphony no longer holds (404) was answered before.
func (s *Stream) answer(ctx context.Context, id int64, outcome error) error {
	ctx, cancel := context.WithTimeout(ctx, ackTimeout)
	defer cancel()
	path := "/commands/" + strconv.FormatInt(id, 10) + "/ack"
	var body io.Reader
	var declined *Declined
	if errors.As(outcome, &declined) {
		path = "/commands/" + strconv.FormatInt(id, 10) + "/decline"
		reason, err := json.Marshal(declineBody{Reason: declined.Reason, Permanent: declined.Permanent, AgentStartedAt: s.AgentStartedAt, Step: declined.Step, Code: declined.Code})
		if err != nil {
			return err
		}
		body = bytes.NewReader(reason)
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, s.base()+path, body)
	if err != nil {
		return err
	}
	request.Header.Set("Authorization", "Bearer "+s.Credential)
	if body != nil {
		request.Header.Set("Content-Type", "application/json")
	}
	response, err := s.HTTP.Do(request)
	if err != nil {
		return err
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(response.Body, 1<<16))
	response.Body.Close()
	if response.StatusCode/100 != 2 && response.StatusCode != http.StatusNotFound {
		return fmt.Errorf("POST %s: %d", path, response.StatusCode)
	}
	return nil
}
