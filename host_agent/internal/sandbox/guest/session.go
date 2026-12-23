package guest

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"sync"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/vmsession"
)

// frameLimit bounds one line of what a session in the VM puts out: a picture of its desktop is far under it.
const frameLimit = 32 << 20

// serveSession runs a person's session in the VM on one call: its body is what the session is opened with, then the
// person's frames, and its answer what the session puts out, one list of frames a line.
func (s *Server) serveSession(w http.ResponseWriter, r *http.Request) {
	control := http.NewResponseController(w)
	// The answer, a refusal too, goes out while the call's body still comes.
	err := control.EnableFullDuplex()
	frames := json.NewDecoder(r.Body)
	var opening vmsession.Opening
	if err == nil {
		err = frames.Decode(&opening)
	}
	switch {
	case err != nil:
	case s.Sessions == nil:
		err = errors.New("the VM opens no session")
	default:
		err = s.Sessions.Refuses(opening)
	}
	if err != nil {
		answerJSON(w, http.StatusUnprocessableEntity, failure{Reason: err.Error()})
		return
	}
	w.WriteHeader(http.StatusOK)
	_ = control.Flush()
	out := json.NewEncoder(w)
	s.Sessions.Serve(r.Context(), opening, inputFrames{frames}, func(put []channel.SessionOutput) error {
		return errors.Join(out.Encode(put), control.Flush())
	})
}

type inputFrames struct{ decoder *json.Decoder }

func (i inputFrames) Next() (channel.SessionInput, error) {
	var frame channel.SessionInput
	err := i.decoder.Decode(&frame)
	return frame, err
}

// Close leaves the body to the call's end: closing it would wait for what the Mac has not sent.
func (inputFrames) Close() error { return nil }

// OpenSession opens a person's session in the VM. It ends with ctx.
func (c *Client) OpenSession(ctx context.Context, opening vmsession.Opening) (vmsession.Carried, error) {
	ctx, cancel := context.WithCancel(ctx)
	body, input := io.Pipe()
	opened := &carriedSession{input: input, encoder: json.NewEncoder(input), cancel: cancel}
	go func() { _ = opened.write(opening) }()
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://vm"+sessionPath, body)
	if err != nil {
		cancel()
		return nil, err
	}
	response, err := c.send(request)
	if err != nil {
		opened.Close()
		return nil, err
	}
	opened.body, opened.lines = response.Body, bufio.NewScanner(response.Body)
	opened.lines.Buffer(nil, frameLimit)
	return opened, nil
}

// carriedSession is a session in the VM, on its own call.
type carriedSession struct {
	mu      sync.Mutex
	encoder *json.Encoder
	input   *io.PipeWriter
	body    io.Closer
	lines   *bufio.Scanner
	cancel  context.CancelFunc
}

func (s *carriedSession) write(value any) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.encoder.Encode(value)
}

// Send gives the session one of the person's frames.
func (s *carriedSession) Send(frame channel.SessionInput) error { return s.write(frame) }

// Next is what the session put out next.
func (s *carriedSession) Next() ([]channel.SessionOutput, error) {
	if !s.lines.Scan() {
		return nil, errors.Join(s.lines.Err(), io.EOF)
	}
	var frames []channel.SessionOutput
	err := json.Unmarshal(s.lines.Bytes(), &frames)
	return frames, err
}

// Close ends the session.
func (s *carriedSession) Close() error {
	s.cancel()
	_ = s.input.CloseWithError(io.ErrClosedPipe)
	if s.body == nil {
		return nil
	}
	return s.body.Close()
}
