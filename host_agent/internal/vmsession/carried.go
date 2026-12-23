package vmsession

import (
	"context"
	"errors"
	"net/http"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
)

// Opening is what a session is opened with: a shell or a watch, sized as the person's window.
type Opening struct {
	Kind string `json:"kind"`
	Cols int    `json:"cols"`
	Rows int    `json:"rows"`
}

// Carried is a session that runs in another machine, a run's VM: the person's frames go to it, and what it puts out comes
// back, its end last.
type Carried interface {
	Send(frame channel.SessionInput) error
	Next() ([]channel.SessionOutput, error)
	Close() error
}

// endsWithin is how long a carried session may take to end once the person closed the window.
const endsWithin = 15 * time.Second

// VMGoneCause is why a carried session ends when its VM goes: the person reads it in their window.
const VMGoneCause = "The run's VM is gone, as it is once its run ends."

// carry passes the session on to where it runs until it ends there.
func (c *session) carry(ctx context.Context, carried Carried) (int, string) {
	defer carried.Close()
	over := make(chan channel.SessionOutput, 1)
	go func() {
		for {
			frames, err := carried.Next()
			for _, frame := range frames {
				if frame.Exit != nil {
					over <- frame
					return
				}
				c.out.pass(frame)
			}
			if err != nil {
				c.logf("the run's VM: %v", err)
				lost := StatusLost
				over <- channel.SessionOutput{Exit: &lost, Cause: VMGoneCause}
				return
			}
		}
	}()
	input := c.input
	var late <-chan time.Time
	for {
		select {
		case end := <-over:
			return *end.Exit, end.Cause
		case frame, open := <-input:
			if !open || frame.End {
				frame, input, late = channel.SessionInput{End: true}, nil, time.After(endsWithin)
			}
			if err := carried.Send(frame); err != nil {
				// Its end says why, or that the VM is gone.
				c.logf("what the person sent did not reach the run's VM: %v", err)
			}
		case <-late:
			return StatusLost, "The session did not end in the run's VM."
		case <-ctx.Done():
			return StatusLost, c.out.lostCause()
		}
	}
}

// pass puts out a frame of a carried session.
func (o *outbox) pass(frame channel.SessionOutput) {
	if len(frame.Output) > 0 {
		o.print(frame.Output)
	}
	if frame.Picture != nil {
		o.picture(frame.Picture)
	}
	if frame.Desktop != nil {
		o.desktop(*frame.Desktop)
	}
}

// Serve runs one session here to its end, for a person whose frames come on input and who is given the session's by send.
// The session ends with input.
func (s *Sessions) Serve(ctx context.Context, opening Opening, input InputStream, send func([]channel.SessionOutput) error) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	served := &Sessions{
		Symphony: &oneStream{input: input, send: send},
		Shell:    s.Shell, Desktop: s.Desktop, Log: s.Log, PictureEvery: s.PictureEvery, RetryEvery: s.RetryEvery,
	}
	served.run(ctx, cancel, &session{owner: served, id: "of the Mac", out: newOutbox(), input: make(chan channel.SessionInput, 64)}, request{Opening: opening})
}

// oneStream is a session's Symphony when the session has one stream each way, and ends with either.
type oneStream struct {
	send  func([]channel.SessionOutput) error
	mu    sync.Mutex
	input InputStream
}

var errStreamOver = &channel.RefusedError{Status: http.StatusNotFound, Message: "the session's stream ended"}

func (o *oneStream) SessionInput(context.Context, string) (InputStream, error) {
	o.mu.Lock()
	defer o.mu.Unlock()
	input := o.input
	if o.input = nil; input == nil {
		return nil, errStreamOver
	}
	return input, nil
}

func (o *oneStream) SendSessionOutput(_ context.Context, _ string, frames []channel.SessionOutput) error {
	if err := o.send(frames); err != nil {
		return errors.Join(errStreamOver, err)
	}
	return nil
}
