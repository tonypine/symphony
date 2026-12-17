// Package hostcommand runs the commands a person gives a Linux host through Symphony (`symphony host
// ssh <host> -- <command>`, the stream's host.command), as the agent's own user, which is root, in
// the host itself and not in a sandbox.
//
// The command text comes on the command stream; everything after goes over the agent channel in
// short requests, each safe to send again (/agent/host_commands/<session id>/...): the claim, which
// Symphony gives once, so a command is never run twice; its standard input, read from an offset; its
// output in numbered pieces, taken only when Symphony has room; whether to stop; and its end.
//
// A command runs in a process group of its own. The group is ended, SIGTERM then SIGKILL, when
// Symphony asks (the person's CLI is gone), at the command's time limit, when Symphony no longer
// knows the command or has not answered for LostAfter, and when the agent stops. With the agent dead
// the limit still holds: each command runs under a process of its own that keeps it (Bound). What a command
// leaves running in the background after it ends by itself stays, as after an SSH session: on a host
// with systemd past the agent's own restarts too, since a command runs in a scope of its own (Scopes).
//
// Only the session id is logged: never the command, its input or its output.
package hostcommand

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/exec"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/commands"
)

// BoundSubcommand is the agent's own subcommand that a command is started through (Bound).
const BoundSubcommand = "bound-host-command"

// Type is the command stream's type of a host command.
const Type = "host.command"

// The exit statuses of a command that did not end by itself: the ones a shell's `timeout`, a Ctrl-C
// and ssh's own failure give.
const (
	StatusTimeLimit   = 124
	StatusNotStarted  = 126
	StatusInterrupted = 130
	StatusLost        = 255
)

// Symphony is the agent channel's part a host command needs (channel.Client).
type Symphony interface {
	ClaimHostCommand(ctx context.Context, sessionID, claim string) error
	HostCommandInput(ctx context.Context, sessionID string, offset int64) (channel.HostCommandInput, error)
	SendHostCommandOutput(ctx context.Context, sessionID string, output channel.HostCommandOutput) error
	HostCommandStopAsked(ctx context.Context, sessionID string) (bool, error)
	EndHostCommand(ctx context.Context, sessionID string, exitStatus int, cause string) error
}

// Runner runs the host's commands, any number at once.
type Runner struct {
	Symphony Symphony
	Log      *log.Logger
	// Scopes runs each command in a systemd scope of its own; nil on a host without systemd.
	Scopes *Scopes
	// LostAfter is how long Symphony may not answer before the command is ended (a minute when zero).
	LostAfter time.Duration
	// KillAfter is how long an ended command has between SIGTERM and SIGKILL (5 s when zero).
	KillAfter time.Duration
	// DrainFor is how long the output of a command that ended may stay open with nothing in it, held
	// by a process it left in the background (2 s when zero).
	DrainFor time.Duration
	// BoundAfter is how long past its time limit a command is left to the agent to end, before its own
	// bound kills it (10 s when zero): longer than KillAfter.
	BoundAfter time.Duration
	// RetryEvery is the wait between tries of a request Symphony did not answer (1 s when zero).
	RetryEvery time.Duration

	mu      sync.Mutex
	running int
	held    bool
	going   sync.WaitGroup
}

// request is what host.command carries beside its type.
type request struct {
	SessionID        string `json:"session_id"`
	Command          string `json:"command"`
	TimeLimitSeconds int    `json:"time_limit_seconds"`
}

// Start takes a host.command and answers at once: the command goes on beside the stream.
func (r *Runner) Start(ctx context.Context, command commands.Command) error {
	var asked request
	if err := json.Unmarshal(command.Data, &asked); err != nil || asked.SessionID == "" || asked.Command == "" || asked.TimeLimitSeconds <= 0 {
		return commands.Decline("host.command carries no session, no command or no time limit")
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.held {
		// Refused, not declined: tried again, it reaches the new build once this agent exits.
		return errors.New("the agent is updating itself: the command starts on its new build")
	}
	r.running++
	r.going.Add(1)
	go func() {
		defer r.going.Done()
		defer func() {
			r.mu.Lock()
			r.running--
			r.mu.Unlock()
		}()
		r.run(ctx, asked)
	}()
	return nil
}

// HoldForUpdate has no command start until ReleaseUpdateHold; declined while one runs, which the
// agent's exit for its new build would end.
func (r *Runner) HoldForUpdate() error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.running > 0 {
		return commands.Decline("a person's command is running on the host")
	}
	r.held = true
	return nil
}

// ReleaseUpdateHold ends the hold of an update that failed.
func (r *Runner) ReleaseUpdateHold() {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.held = false
}

// Wait returns once every command ended, after the context they were started with did.
func (r *Runner) Wait() { r.going.Wait() }

// end is how a command ended: its exit status, and why when it did not end by itself.
type end struct {
	status int
	cause  string
}

func (r *Runner) run(ctx context.Context, asked request) {
	link := &link{session: asked.SessionID, heard: time.Now(), lostAfter: orDefault(r.LostAfter, time.Minute), retryEvery: orDefault(r.RetryEvery, time.Second)}
	claim := newClaim()
	if err := link.try(ctx, func(ctx context.Context) error { return r.Symphony.ClaimHostCommand(ctx, asked.SessionID, claim) }); err != nil {
		r.Log.Printf("host command %s outcome=not_started: %v", asked.SessionID, err)
		return
	}
	r.Log.Printf("host command %s started", asked.SessionID)
	ended := r.carry(ctx, link, asked)
	r.Log.Printf("host command %s ended status=%d cause=%q", asked.SessionID, ended.status, ended.cause)
	// The agent's own stop ended ctx: Symphony is still told, shortly.
	last, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	if ctx.Err() == nil {
		last = ctx
	}
	err := link.try(last, func(ctx context.Context) error {
		return r.Symphony.EndHostCommand(ctx, asked.SessionID, ended.status, ended.cause)
	})
	if err != nil {
		r.Log.Printf("host command %s: its end was not taken: %v", asked.SessionID, err)
	}
}

// carry runs the command with its streams carried to and from Symphony until it ended and its
// output was taken.
func (r *Runner) carry(ctx context.Context, link *link, asked request) end {
	agent, err := os.Executable()
	if err != nil {
		return end{StatusNotStarted, "The command did not start: " + err.Error()}
	}
	timeLimit := time.Duration(asked.TimeLimitSeconds) * time.Second
	bounded := func(running string) []string {
		bound := timeLimit + orDefault(r.BoundAfter, 10*time.Second)
		return []string{agent, BoundSubcommand, running, bound.String(), shell(), "-c", asked.Command}
	}
	var command *exec.Cmd
	if r.Scopes != nil {
		command = r.Scopes.command(ctx, asked.SessionID, bounded(r.Scopes.running(asked.SessionID)))
	}
	if command == nil {
		command = exec.Command(agent, bounded("")[1:]...)
	} else {
		over, err := r.Scopes.keep(asked.SessionID)
		if err != nil {
			return end{StatusNotStarted, "The command did not start: " + err.Error()}
		}
		defer over()
	}
	command.Dir, command.Env = homeAndEnvironment()
	inItsOwnGroup(command)
	streams, err := pipesOf(command)
	if err != nil {
		return end{StatusNotStarted, "The command did not start: " + err.Error()}
	}
	defer streams.close()
	if err := command.Start(); err != nil {
		return end{StatusNotStarted, "The command did not start: " + err.Error()}
	}
	streams.closeChildSide()

	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	stopping := make(chan end, 1)
	stop := func(why end) {
		select {
		case stopping <- why:
		default:
		}
	}
	output := newOutbox()
	go r.carryInput(ctx, link, streams.input, stop)
	go r.watchForStop(ctx, link, stop)
	sent := make(chan struct{})
	go func() {
		defer close(sent)
		r.sendOutput(ctx, link, output, stop)
	}()
	ended, cut := make(chan struct{}), make(chan struct{})
	// Past the limit only what the pipes hold is read, whoever holds them open.
	cutOutput := func() {
		close(cut)
		for _, pipe := range []*os.File{streams.stdout, streams.stderr} {
			_ = pipe.SetReadDeadline(time.Now())
		}
	}
	var reading sync.WaitGroup
	for name, pipe := range map[string]*os.File{"stdout": streams.stdout, "stderr": streams.stderr} {
		reading.Add(1)
		go func() {
			defer reading.Done()
			readOutput(pipe, name, output, ended, cut, orDefault(r.DrainFor, 2*time.Second))
		}()
	}
	var exit error
	go func() {
		exit = command.Wait()
		if endedBySignal(exit) {
			// Its parent (Bound) was killed, not the command, which the parent would say as a status: nothing
			// else ends it now.
			signalGroup(command, true)
			_ = r.Scopes.end(context.WithoutCancel(ctx), asked.SessionID)
		}
		close(ended)
		for _, pipe := range []*os.File{streams.stdout, streams.stderr} {
			_ = pipe.SetReadDeadline(time.Now().Add(orDefault(r.DrainFor, 2*time.Second)))
		}
	}()
	read := make(chan struct{})
	go func() { <-ended; reading.Wait(); output.close(); close(read) }()

	var limited *end
	limit := time.NewTimer(timeLimit)
	defer limit.Stop()
	overLimit := limit.C
	for {
		select {
		case <-read:
			// Its output is all here: only Symphony's taking it is left, which the limit is not for.
			read, overLimit = nil, nil
		case <-sent:
			if limited != nil {
				return *limited
			}
			if endedBySignal(exit) {
				return end{exitStatus(exit), "The command was ended: the process that keeps its time limit was killed, as when the host runs out of memory."}
			}
			return end{status: exitStatus(exit)}
		case <-overLimit:
			overLimit = nil
			if closed(ended) {
				// It ended by itself: its output only waits for the person, or is held open by what it left.
				cutOutput()
				continue
			}
			// Ended, its output still carried: the person reads how far it came.
			limited = &end{StatusTimeLimit, fmt.Sprintf("The command was stopped at its time limit of %s.", timeLimit)}
			go func() {
				r.endGroup(command, ended)
				// What is left holding its output open left the group: the person does not wait for it.
				cutOutput()
				reading.Wait()
				output.close()
			}()
		case <-ctx.Done():
			stop(end{StatusLost, "The host's agent stopped while the command ran, and ended it."})
			return r.stopped(command, ended, output, <-stopping)
		case why := <-stopping:
			return r.stopped(command, ended, output, why)
		}
	}
}

// stopped ends the command at once, its output dropped: no one reads it any more.
func (r *Runner) stopped(command *exec.Cmd, ended <-chan struct{}, output *outbox, why end) end {
	output.discard()
	r.endGroup(command, ended)
	select {
	case <-ended:
	case <-time.After(orDefault(r.KillAfter, 5*time.Second)):
		why.cause += " It has not ended yet."
	}
	return why
}

// endGroup sends the command's group SIGTERM, then SIGKILL for what is left once the command ended or
// KillAfter passed.
func (r *Runner) endGroup(command *exec.Cmd, ended <-chan struct{}) {
	signalGroup(command, false)
	select {
	case <-ended:
	case <-time.After(orDefault(r.KillAfter, 5*time.Second)):
	}
	signalGroup(command, true)
}

// carryInput writes what Symphony holds of the command's standard input to it, until its end or until
// the command reads no more.
func (r *Runner) carryInput(ctx context.Context, link *link, input *os.File, stop func(end)) {
	defer input.Close()
	var offset int64
	for {
		var piece channel.HostCommandInput
		err := link.try(ctx, func(ctx context.Context) (err error) {
			piece, err = r.Symphony.HostCommandInput(ctx, link.session, offset)
			return err
		})
		if err != nil {
			stopIfLost(ctx, err, stop)
			return
		}
		if _, err := input.Write(piece.Data); err != nil {
			return
		}
		offset += int64(len(piece.Data))
		if piece.End {
			return
		}
	}
}

func (r *Runner) watchForStop(ctx context.Context, link *link, stop func(end)) {
	for {
		var asked bool
		err := link.try(ctx, func(ctx context.Context) (err error) {
			asked, err = r.Symphony.HostCommandStopAsked(ctx, link.session)
			return err
		})
		if err != nil {
			stopIfLost(ctx, err, stop)
			return
		}
		if asked {
			stop(end{StatusInterrupted, "The command was interrupted, and ended on the host."})
			return
		}
	}
}

func (r *Runner) sendOutput(ctx context.Context, link *link, output *outbox, stop func(end)) {
	for number := int64(1); ; number++ {
		piece, ok := output.take()
		if !ok {
			return
		}
		piece.Number = number
		if err := link.try(ctx, func(ctx context.Context) error { return r.Symphony.SendHostCommandOutput(ctx, link.session, piece) }); err != nil {
			stopIfLost(ctx, err, stop)
			output.discard()
			// carry returns on the stop, never on this goroutine's end.
			<-ctx.Done()
			return
		}
	}
}

// stopIfLost ends the command whose request failed, unless the agent's own stop failed it: carry ends
// that one, and says so.
func stopIfLost(ctx context.Context, err error, stop func(end)) {
	if ctx.Err() == nil {
		stop(lost(err))
	}
}

func lost(err error) end {
	return end{StatusLost, "The host's agent lost Symphony while the command ran, and ended it: " + err.Error()}
}

// link is one command's way to Symphony: when it last answered, shared by the command's requests.
type link struct {
	session               string
	lostAfter, retryEvery time.Duration
	mu                    sync.Mutex
	heard                 time.Time
}

// try sends a request until Symphony takes it. An answer that Symphony is busy (503: no room for the
// output yet) is sent again at once; none, or a proxy's, again every retryEvery until Symphony has
// not answered any of the command's requests for lostAfter. A refusal of the command itself (404, 409,
// 422) is final.
func (l *link) try(ctx context.Context, send func(context.Context) error) error {
	for {
		asked := time.Now()
		err := send(ctx)
		var refused *channel.RefusedError
		switch {
		case err == nil:
			l.answered(asked)
			return nil
		case ctx.Err() != nil:
			return ctx.Err()
		case errors.As(err, &refused) && refused.Code != "":
			if refused.Status == http.StatusServiceUnavailable {
				l.answered(asked)
				if time.Since(asked) > 100*time.Millisecond {
					continue
				}
			} else if refused.Status == http.StatusNotFound || refused.Status == http.StatusConflict || refused.Status == http.StatusUnprocessableEntity {
				return err
			}
		}
		if silent := l.silent(); silent > l.lostAfter {
			return fmt.Errorf("it has not answered for %s: %w", silent.Round(time.Second), err)
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(l.retryEvery):
		}
	}
}

func (l *link) answered(at time.Time) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if at.After(l.heard) {
		l.heard = at
	}
}

func (l *link) silent() time.Duration {
	l.mu.Lock()
	defer l.mu.Unlock()
	return time.Since(l.heard)
}

func newClaim() string {
	random := make([]byte, 16)
	_, _ = rand.Read(random)
	return hex.EncodeToString(random)
}

func orDefault(given, usual time.Duration) time.Duration {
	if given == 0 {
		return usual
	}
	return given
}
