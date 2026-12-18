package vmsession

import (
	"context"
	"sync"

	"github.com/tonypine/symphony/host_agent/internal/channel"
)

// maxSend is the most of the shell's output one send carries.
const maxSend = 256 << 10

// maxKept is the most of the shell's output that waits for Symphony, as much as Symphony keeps for the person: a
// shell that prints faster than it is sent drops its oldest output, never grows the agent without limit.
const maxKept = 1 << 20

// outbox is what the session put out and Symphony has not taken yet: the shell's output in order, the
// newest picture only (an older one is of no use once a newer came), the desktop's states (the newest one, after
// each that carries a refusal or a notice: those are never replaced unsent), and the end.
type outbox struct {
	mu      sync.Mutex
	ready   chan struct{}
	printed []byte
	pic     []byte
	states  []channel.SessionDesktop
	end     *channel.SessionOutput
	lost    string
}

func newOutbox() *outbox { return &outbox{ready: make(chan struct{}, 1)} }

func (o *outbox) wake() {
	select {
	case o.ready <- struct{}{}:
	default:
	}
}

func (o *outbox) print(data []byte) {
	o.mu.Lock()
	o.printed = append(o.printed, data...)
	if over := len(o.printed) - maxKept; over > 0 {
		o.printed = o.printed[over:]
	}
	o.mu.Unlock()
	o.wake()
}

func (o *outbox) picture(data []byte) {
	o.mu.Lock()
	o.pic = data
	o.mu.Unlock()
	o.wake()
}

func (o *outbox) desktop(state channel.SessionDesktop) {
	o.mu.Lock()
	if last := len(o.states) - 1; last >= 0 && o.states[last].Refusal == "" && o.states[last].Notice == "" {
		o.states[last] = state
	} else {
		o.states = append(o.states, state)
	}
	o.mu.Unlock()
	o.wake()
}

// lose keeps why the session was lost, for its end.
func (o *outbox) lose(cause string) {
	o.mu.Lock()
	if o.lost == "" {
		o.lost = cause
	}
	o.mu.Unlock()
}

func (o *outbox) lostCause() string {
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.lost == "" {
		return "The session's connection to Symphony was lost."
	}
	return o.lost
}

func (o *outbox) finish(status int, cause string) {
	o.mu.Lock()
	o.end = &channel.SessionOutput{Exit: &status, Cause: cause}
	o.mu.Unlock()
	o.wake()
}

// take waits for something to send and answers it, with last once the end is in it; nothing, not last, when
// ctx ended first.
func (o *outbox) take(ctx context.Context) ([]channel.SessionOutput, bool) {
	for {
		o.mu.Lock()
		var frames []channel.SessionOutput
		if len(o.printed) > 0 {
			count := min(len(o.printed), maxSend)
			frames = append(frames, channel.SessionOutput{Output: append([]byte(nil), o.printed[:count]...)})
			o.printed = o.printed[count:]
		}
		for _, state := range o.states {
			frames = append(frames, channel.SessionOutput{Desktop: &state})
		}
		o.states = nil
		if o.pic != nil {
			frames = append(frames, channel.SessionOutput{Picture: o.pic})
			o.pic = nil
		}
		last := false
		if o.end != nil && len(o.printed) == 0 {
			frames = append(frames, *o.end)
			last = true
		}
		o.mu.Unlock()
		if len(frames) > 0 {
			return frames, last
		}
		select {
		case <-o.ready:
		case <-ctx.Done():
			o.mu.Lock()
			end := o.end
			o.mu.Unlock()
			if end != nil {
				continue
			}
			return nil, false
		}
	}
}
