// Package commands is the agent's side of the host's command stream on Symphony's agent channel:
// GET /agent/commands, a server-sent events stream of what Symphony sends the runs placed on this
// host (run.start, run.stop, run.remove, run.steer, answer), a machine's host VM (vm.restart,
// vm.recreate, vm.reconfigure) and the agent itself (agent.update), POST /agent/commands/<id>/ack once a
// command was accepted, and POST /agent/commands/<id>/decline with the reason once the handler
// declined it (Decline: no runner on the host will take it), whether the decline is permanent
// (DeclinePermanently: the command cannot succeed on this host until a person acts), and when the
// declining agent started (AgentStartedAt), on which Symphony keys a permanent decline.
//
// The stream is held open and reconnected with backoff when it drops, resuming with
// Last-Event-ID after the last command handled. A command handled but whose ack or decline failed
// is answered again on the next connection without being handled twice. A command the handler
// refuses (any other error) is logged and not acked: Symphony keeps it, and sends it again to a
// stream that connects without Last-Event-ID (the agent's next start).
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

	// lastEventID is the last command handled, or refused; acceptedID one handled whose answer
	// failed, and outcome what the handler said of it (nil, or a *Declined).
	lastEventID int64
	acceptedID  int64
	outcome     error
}

// Declined is a handler's answer to a command no runner on the host will take: Symphony is told
// why, and does not send the command again. Permanent says the same command cannot succeed on this
// host until a person acts (the agent restarted with another setup, or Symphony on another build);
// a decline that is not may succeed when sent again.
type Declined struct {
	Reason    string
	Permanent bool
}

func (d *Declined) Error() string { return "declined: " + d.Reason }

// Decline is the handler's answer to a command it declines, saying why.
func Decline(reason string) error { return &Declined{Reason: reason} }

// DeclinePermanently is the handler's answer to a command it declines that cannot succeed on this
// host until a person acts, saying why.
func DeclinePermanently(reason string) error { return &Declined{Reason: reason, Permanent: true} }

const ackTimeout = 30 * time.Second

// declineBody is what POST /agent/commands/<id>/decline carries.
type declineBody struct {
	Reason         string `json:"reason"`
	Permanent      bool   `json:"permanent"`
	AgentStartedAt string `json:"agent_started_at,omitempty"`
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

// Run hands each command to handler, in order and once, and acks the ones it accepts (a nil
// error), until ctx ends.
func (s *Stream) Run(ctx context.Context, handler func(Command) error) error {
	backoff := s.MinBackoff
	for {
		connected, err := s.session(ctx, handler)
		if ctx.Err() != nil {
			return nil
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
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, s.BaseURL+"/commands", nil)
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
		return false, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return false, fmt.Errorf("GET /commands: %d", response.StatusCode)
	}
	reader := bufio.NewReader(response.Body)
	var data []string
	for {
		line, err := reader.ReadString('\n')
		if errors.Is(err, io.EOF) {
			return true, errStreamEnded
		}
		if err != nil {
			return true, err
		}
		line = strings.TrimRight(line, "\r\n")
		if line == "" {
			if len(data) > 0 {
				if err := s.dispatch(ctx, strings.Join(data, "\n"), handler); err != nil {
					return true, err
				}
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

func (s *Stream) dispatch(ctx context.Context, data string, handler func(Command) error) error {
	var command Command
	if err := json.Unmarshal([]byte(data), &command); err != nil {
		s.Log.Printf("command stream: unreadable command: %v", err)
		return nil
	}
	command.Data = json.RawMessage(data)
	if command.ID <= s.lastEventID {
		return nil
	}
	if command.ID != s.acceptedID {
		err := handler(command)
		var declined *Declined
		if err != nil && !errors.As(err, &declined) {
			s.Log.Printf("command %d (%s, run %s) refused: %v", command.ID, command.Type, command.RunID, err)
			s.lastEventID = command.ID
			return nil
		}
		s.acceptedID, s.outcome = command.ID, err
	}
	if err := s.answer(ctx, command.ID, s.outcome); err != nil {
		return fmt.Errorf("answer %d: %w", command.ID, err)
	}
	s.lastEventID = command.ID
	if s.Answered != nil {
		s.Answered(command, s.outcome)
	}
	return nil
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
		reason, err := json.Marshal(declineBody{Reason: declined.Reason, Permanent: declined.Permanent, AgentStartedAt: s.AgentStartedAt})
		if err != nil {
			return err
		}
		body = bytes.NewReader(reason)
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, s.BaseURL+path, body)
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
