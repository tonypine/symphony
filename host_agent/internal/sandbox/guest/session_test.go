//go:build !windows

package guest

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"os/user"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/vmsession"
)

// person is Symphony's side of one session: what the person sends, and what the session put out.
type person struct {
	sends chan channel.SessionInput
	mu    sync.Mutex
	put   []channel.SessionOutput
	ended chan channel.SessionOutput
}

func newPerson() *person {
	return &person{sends: make(chan channel.SessionInput, 16), ended: make(chan channel.SessionOutput, 1)}
}

func (p *person) SessionInput(context.Context, string) (vmsession.InputStream, error) { return p, nil }
func (p *person) Close() error                                                        { return nil }
func (p *person) Next() (channel.SessionInput, error) {
	frame, open := <-p.sends
	if !open {
		return frame, io.EOF
	}
	return frame, nil
}

func (p *person) SendSessionOutput(_ context.Context, _ string, frames []channel.SessionOutput) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	for _, frame := range frames {
		p.put = append(p.put, frame)
		if frame.Exit != nil {
			p.ended <- frame
		}
	}
	return nil
}

func (p *person) sees(is func(channel.SessionOutput) bool) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	for _, frame := range p.put {
		if is(frame) {
			return true
		}
	}
	return false
}

func (p *person) end(t *testing.T) channel.SessionOutput {
	t.Helper()
	select {
	case end := <-p.ended:
		return end
	case <-time.After(20 * time.Second):
		t.Fatalf("the session did not end: %+v", p.put)
		return channel.SessionOutput{}
	}
}

func eventually(t *testing.T, what string, is func() bool) {
	t.Helper()
	for deadline := time.Now().Add(10 * time.Second); time.Now().Before(deadline); time.Sleep(5 * time.Millisecond) {
		if is() {
			return
		}
	}
	t.Fatal("never: " + what)
}

// screen is the VM's desktop.
type screen struct {
	mu       sync.Mutex
	held     bool
	events   []string
	stopHere chan error
}

func (s *screen) Picture(_ context.Context, view string) ([]byte, error) {
	return []byte("picture of " + view), nil
}
func (s *screen) RunWaiting() bool                 { return true }
func (s *screen) Watch() (<-chan struct{}, func()) { return nil, func() {} }
func (s *screen) TakeControl(context.Context) (vmsession.Hands, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.held = true
	return s, nil
}
func (s *screen) Send(event json.RawMessage) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.events = append(s.events, string(event))
	return nil
}
func (s *screen) Release() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.held = false
}
func (s *screen) Stopped() <-chan error { return s.stopHere }
func (s *screen) isHeld() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.held
}

// onTheMac is the Mac's side of the sessions of the VM connect reaches, for one person.
func onTheMac(connect func() *Client, person *person) *vmsession.Sessions {
	return &vmsession.Sessions{Symphony: person, RetryEvery: time.Millisecond, InRun: func(ctx context.Context, _ string, opening vmsession.Opening) (vmsession.Carried, error) {
		return connect().OpenSession(ctx, opening)
	}}
}

func open(t *testing.T, ctx context.Context, sessions *vmsession.Sessions, kind string) {
	t.Helper()
	data := []byte(`{"session_id":"s1","run_id":"run-1","cols":80,"rows":24,"kind":"` + kind + `"}`)
	if err := sessions.Start(ctx, commands.Command{Type: vmsession.Type, Data: data}); err != nil {
		t.Fatal(err)
	}
}

func TestAShellOpensInTheVMAndEndsWithItsStatus(t *testing.T) {
	account, _ := user.Current()
	connect := linkTo(t, &Server{Sessions: &vmsession.Sessions{Shell: vmsession.LoginShell(account.Username)}})
	person := newPerson()
	sessions := onTheMac(connect, person)
	open(t, context.Background(), sessions, "shell")
	person.sends <- channel.SessionInput{Size: &channel.SessionSize{Cols: 132, Rows: 40}}
	person.sends <- channel.SessionInput{Input: []byte("stty size; exit 3\n")}
	end := person.end(t)
	sessions.Wait()
	var printed strings.Builder
	for _, frame := range person.put {
		printed.Write(frame.Output)
	}
	if *end.Exit != 3 || !strings.Contains(printed.String(), "40 132") {
		t.Fatalf("exit %d (%s), printed %q", *end.Exit, end.Cause, printed.String())
	}
}

func TestADesktopIsWatchedAndHeldInTheVMUntilThePersonClosesTheWindow(t *testing.T) {
	screen := &screen{}
	connect := linkTo(t, &Server{Sessions: &vmsession.Sessions{Desktop: screen, PictureEvery: 5 * time.Millisecond}})
	person := newPerson()
	sessions := onTheMac(connect, person)
	open(t, context.Background(), sessions, "watch")
	eventually(t, "a picture came", func() bool {
		return person.sees(func(frame channel.SessionOutput) bool { return string(frame.Picture) == "picture of desktop" })
	})
	person.sends <- channel.SessionInput{Control: "take"}
	person.sends <- channel.SessionInput{Event: []byte(`{"type":"key"}`)}
	eventually(t, "the person holds the desktop, and a run waits for it", func() bool {
		return person.sees(func(frame channel.SessionOutput) bool {
			return frame.Desktop != nil && frame.Desktop.Controlled && frame.Desktop.RunWaiting
		})
	})
	person.sends <- channel.SessionInput{End: true}
	if end := person.end(t); *end.Exit != 0 {
		t.Fatalf("exit %d (%s)", *end.Exit, end.Cause)
	}
	if screen.isHeld() || len(screen.events) != 1 || screen.events[0] != `{"type":"key"}` {
		t.Fatalf("held %v, events %q", screen.isHeld(), screen.events)
	}
}

// The agent's end, or a window whose connection is lost, leaves nobody's hands on the desktop.
func TestASessionTheMacLosesIsOverInTheVM(t *testing.T) {
	screen := &screen{}
	connect := linkTo(t, &Server{Sessions: &vmsession.Sessions{Desktop: screen, PictureEvery: 5 * time.Millisecond, RetryEvery: time.Millisecond}})
	person := newPerson()
	sessions := onTheMac(connect, person)
	ctx, cancel := context.WithCancel(context.Background())
	open(t, ctx, sessions, "watch")
	person.sends <- channel.SessionInput{Control: "take"}
	eventually(t, "the person holds the desktop", screen.isHeld)
	cancel()
	if end := person.end(t); *end.Exit != vmsession.StatusLost {
		t.Fatalf("exit %d", *end.Exit)
	}
	eventually(t, "the desktop is given back", func() bool { return !screen.isHeld() })
}

func TestASessionTheVMCannotOpenSaysWhy(t *testing.T) {
	connect := linkTo(t, &Server{Sessions: &vmsession.Sessions{}})
	person := newPerson()
	open(t, context.Background(), onTheMac(connect, person), "watch")
	if end := person.end(t); *end.Exit != vmsession.StatusLost || !strings.Contains(end.Cause, "this VM has no desktop to watch") {
		t.Fatalf("ended with %+v", end)
	}
	if _, err := linkTo(t, &Server{})().OpenSession(context.Background(), vmsession.Opening{Kind: "shell", Cols: 80, Rows: 24}); err == nil {
		t.Fatal("a VM's server with no sessions opened one")
	}
}

func TestASessionEndsWithItsVM(t *testing.T) {
	gone := make(chan struct{})
	person := newPerson()
	sessions := &vmsession.Sessions{Symphony: person, InRun: func(context.Context, string, vmsession.Opening) (vmsession.Carried, error) {
		return goneVM{gone}, nil
	}}
	open(t, context.Background(), sessions, "watch")
	close(gone)
	if end := person.end(t); *end.Exit != vmsession.StatusLost || end.Cause != vmsession.VMGoneCause {
		t.Fatalf("ended with %+v", end)
	}
}

type goneVM struct{ gone chan struct{} }

func (goneVM) Send(channel.SessionInput) error { return errors.New("gone") }
func (g goneVM) Next() ([]channel.SessionOutput, error) {
	<-g.gone
	return nil, io.EOF
}
func (goneVM) Close() error { return nil }
