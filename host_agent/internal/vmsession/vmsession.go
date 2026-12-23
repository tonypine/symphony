// Package vmsession runs a person's live sessions on the VM (Symphony's session.open): a login shell in a
// terminal, or a Mac's desktop as its user sees it, with the person's hands on it while they hold control.
//
// The command stream carries only session.open. The session's bytes go on connections of its own: one long
// request whose answer is what the person sends (channel.Client.SessionInput), and short requests, one after
// the other, with what the session put out (channel.Client.SendSessionOutput). What came out while a send was
// on its way goes in the next one, so a slow connection sends fewer, larger requests and never falls behind.
//
// Only the session id is logged: never what is typed, printed or pictured.
package vmsession

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"maps"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/commands"
)

// Type is the command stream's type of a live session.
const Type = "session.open"

// StatusLost is the exit status of a session that ended without its shell's.
const StatusLost = 255

// UpdateCause is why the sessions open when the agent updates itself end: the person reads it in their window.
const UpdateCause = "The VM's agent is updating itself: open the session again in a minute."

// Symphony is the agent channel's part a session needs (channel.Client).
type Symphony interface {
	SessionInput(ctx context.Context, sessionID string) (InputStream, error)
	SendSessionOutput(ctx context.Context, sessionID string, frames []channel.SessionOutput) error
}

// InputStream is the person's frames, as they come (channel.SessionInputStream).
type InputStream interface {
	Next() (channel.SessionInput, error)
	Close() error
}

// Terminal is a login shell in a pseudo-terminal: what it prints is read, what is typed written.
type Terminal interface {
	io.ReadWriter
	Resize(cols, rows int) error
	// Hangup ends the shell as a closed terminal does.
	Hangup()
	// Wait is the shell's exit status once it ended.
	Wait() int
}

// Desktop is a Mac's desktop, as a Watch window sees it and a person's hands drive it.
type Desktop interface {
	// Picture is the desktop as its user sees it, JPEG: all of it (ViewDesktop), or the front app's window (ViewApp).
	Picture(ctx context.Context, view string) ([]byte, error)
	// TakeControl gives the person the desktop: their events go to it until the hands are given back.
	TakeControl(ctx context.Context) (Hands, error)
	// RunWaiting is whether a run waits for the desktop; each Watch is told when that may have changed, until stop.
	RunWaiting() bool
	Watch() (changed <-chan struct{}, stop func())
}

// What a Watch window shows.
const (
	ViewDesktop = "desktop"
	ViewApp     = "app"
)

// Hands drive the desktop for the person who holds control. Stopped is told, with why, when they stop on their
// own (the input helper ended).
type Hands interface {
	Send(event json.RawMessage) error
	Release()
	Stopped() <-chan error
}

// Sessions runs the VM's live sessions, any number at once.
type Sessions struct {
	Symphony Symphony
	Log      *log.Logger
	// Shell starts the login shell of a session sized cols x rows; nil on a VM that takes none.
	Shell func(ctx context.Context, cols, rows int) (Terminal, error)
	// Desktop is the VM's desktop; nil on a VM that has none to watch.
	Desktop Desktop
	// InRun opens a session in the VM of the run run, or says why there is none; nil where the runs have no VM of their own.
	// With it every session is a run's, and none opens here.
	InRun func(ctx context.Context, run string, opening Opening) (Carried, error)
	// PictureEvery is the time between two pictures of the desktop (a second when zero).
	PictureEvery time.Duration
	// LostAfter is how long Symphony may not answer before the session is ended (a minute when zero).
	LostAfter time.Duration
	// RetryEvery is the wait between tries of a request Symphony did not answer (a second when zero).
	RetryEvery time.Duration
	// EndWithin is how long an update waits for the sessions it ends to send their end (ten seconds when zero).
	EndWithin time.Duration

	mu    sync.Mutex
	open  map[*session]context.CancelFunc
	held  bool
	going sync.WaitGroup
}

// request is what session.open carries beside its type.
type request struct {
	Opening
	SessionID string `json:"session_id"`
	RunID     string `json:"run_id"`
}

// Refuses is why no session opens here as asked; nil when one does.
func (s *Sessions) Refuses(asked Opening) error {
	switch {
	case asked.Cols <= 0 || asked.Rows <= 0:
		return errors.New("the session has no window size")
	case asked.Kind != "shell" && asked.Kind != "watch":
		return errors.New("a session is a shell or a watch")
	case s.InRun != nil:
		return nil
	case asked.Kind == "shell" && s.Shell == nil:
		return errors.New("this VM opens no shell")
	case asked.Kind == "watch" && s.Desktop == nil:
		return errors.New("this VM has no desktop to watch")
	}
	return nil
}

// Start takes a session.open and answers at once: the session goes on beside the stream.
func (s *Sessions) Start(ctx context.Context, command commands.Command) error {
	var asked request
	if err := json.Unmarshal(command.Data, &asked); err != nil || asked.SessionID == "" {
		return commands.Decline("session.open carries no session")
	}
	if err := s.Refuses(asked.Opening); err != nil {
		return commands.Decline(err.Error())
	}
	if s.InRun != nil && asked.RunID == "" {
		return commands.Decline("a session on this Mac opens in a run's VM, and session.open names no run")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.held {
		return errors.New("the agent is updating itself: the session opens on its new build")
	}
	ctx, cancel := context.WithCancel(ctx)
	current := &session{owner: s, id: asked.SessionID, out: newOutbox(), input: make(chan channel.SessionInput, 64)}
	if s.open == nil {
		s.open = map[*session]context.CancelFunc{}
	}
	s.open[current] = cancel
	s.going.Add(1)
	go func() {
		defer s.going.Done()
		defer func() {
			s.mu.Lock()
			delete(s.open, current)
			s.mu.Unlock()
		}()
		defer cancel()
		s.run(ctx, cancel, current, asked)
	}()
	return nil
}

// HoldForUpdate has no session open until ReleaseUpdateHold. Those open go on: a person's session never holds an
// update off, and an update whose install fails leaves them as they are. EndForUpdate ends them once it is installed.
func (s *Sessions) HoldForUpdate() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.held = true
	return nil
}

// EndForUpdate ends the sessions open once the agent's new build is installed, each told why (UpdateCause): the
// agent's exit for it would end them anyway. It waits up to EndWithin for their ends to be sent.
func (s *Sessions) EndForUpdate() {
	s.mu.Lock()
	ending := make(map[*session]context.CancelFunc, len(s.open))
	maps.Copy(ending, s.open)
	s.mu.Unlock()
	for current, cancel := range ending {
		current.out.lose(UpdateCause)
		cancel()
	}
	ended := make(chan struct{})
	go func() {
		s.going.Wait()
		close(ended)
	}()
	select {
	case <-ended:
	case <-time.After(s.endWithin()):
		s.logf("update: the sessions ended for it did not send their end within %s", s.endWithin())
	}
}

// ReleaseUpdateHold ends the hold of an update that failed.
func (s *Sessions) ReleaseUpdateHold() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.held = false
}

// Wait returns once every session ended, after the context they were started with did.
func (s *Sessions) Wait() { s.going.Wait() }

func (s *Sessions) logf(format string, args ...any) {
	if s.Log != nil {
		s.Log.Printf(format, args...)
	}
}

func (s *Sessions) lostAfter() time.Duration    { return orDefault(s.LostAfter, time.Minute) }
func (s *Sessions) retryEvery() time.Duration   { return orDefault(s.RetryEvery, time.Second) }
func (s *Sessions) pictureEvery() time.Duration { return orDefault(s.PictureEvery, time.Second) }
func (s *Sessions) endWithin() time.Duration    { return orDefault(s.EndWithin, 10*time.Second) }

func orDefault(value, otherwise time.Duration) time.Duration {
	if value > 0 {
		return value
	}
	return otherwise
}

// session is one session's state on this side.
type session struct {
	owner *Sessions
	id    string
	out   *outbox
	input chan channel.SessionInput
}

func (s *Sessions) run(ctx context.Context, cancel context.CancelFunc, current *session, asked request) {
	s.logf("session %s: opened (%s)", asked.SessionID, asked.Kind)
	sent := make(chan struct{})
	go func() {
		defer close(sent)
		current.send(ctx, cancel)
	}()
	go current.read(ctx, cancel)
	var exit int
	var cause string
	if s.InRun != nil {
		if carried, err := s.InRun(ctx, asked.RunID, asked.Opening); err != nil {
			exit, cause = StatusLost, fmt.Sprintf("The session could not open in the run's VM: %v", err)
		} else {
			exit, cause = current.carry(ctx, carried)
		}
	} else if asked.Kind == "shell" {
		exit, cause = current.shell(ctx, asked.Cols, asked.Rows)
	} else {
		exit, cause = current.watch(ctx)
	}
	current.out.finish(exit, cause)
	<-sent
	s.logf("session %s: ended with %d", asked.SessionID, exit)
}

// read takes the person's frames from Symphony until the session ends: a broken stream is opened again, for
// as long as Symphony answers within LostAfter.
func (c *session) read(ctx context.Context, cancel context.CancelFunc) {
	defer close(c.input)
	lostAt := time.Now().Add(c.owner.lostAfter())
	for ctx.Err() == nil {
		stream, err := c.owner.Symphony.SessionInput(ctx, c.id)
		if err != nil {
			if gone(err) || time.Now().After(lostAt) {
				c.out.lose(fmt.Sprintf("Symphony's connection for the session could not be opened: %v", err))
				cancel()
				return
			}
			sleep(ctx, c.owner.retryEvery())
			continue
		}
		for {
			frame, err := stream.Next()
			if err != nil {
				c.logf("the input broke off, opened again: %v", err)
				break
			}
			lostAt = time.Now().Add(c.owner.lostAfter())
			if frame.End {
				stream.Close()
				c.input <- frame
				return
			}
			select {
			case c.input <- frame:
			case <-ctx.Done():
				stream.Close()
				return
			}
		}
		stream.Close()
	}
}

// send gives Symphony what the session put out, in order, until its end is sent.
func (c *session) send(ctx context.Context, cancel context.CancelFunc) {
	for {
		// Until the end is sent, even once the session was ended here (an update): run always gives one.
		frames, last := c.out.take()
		lostAt := time.Now().Add(c.owner.lostAfter())
		for {
			err := c.owner.Symphony.SendSessionOutput(context.WithoutCancel(ctx), c.id, frames)
			if err == nil {
				break
			}
			if gone(err) || time.Now().After(lostAt) {
				cancel()
				return
			}
			sleep(context.Background(), c.owner.retryEvery())
		}
		if last {
			return
		}
	}
}

// gone is whether Symphony no longer knows the session: it ended there, or Symphony restarted.
func gone(err error) bool {
	var refused *channel.RefusedError
	return errors.As(err, &refused) && refused.Status == 404
}

func sleep(ctx context.Context, wait time.Duration) {
	select {
	case <-ctx.Done():
	case <-time.After(wait):
	}
}

// shell runs the login shell until it ends, or the person ends the session.
func (c *session) shell(ctx context.Context, cols, rows int) (int, string) {
	terminal, err := c.owner.Shell(ctx, cols, rows)
	if err != nil {
		return StatusLost, fmt.Sprintf("The shell could not start: %v", err)
	}
	printed := make(chan struct{})
	go func() {
		defer close(printed)
		buffer := make([]byte, 32<<10)
		for {
			count, err := terminal.Read(buffer)
			if count > 0 {
				c.out.print(buffer[:count])
			}
			if err != nil {
				return
			}
		}
	}()
	waited := make(chan int, 1)
	go func() { waited <- terminal.Wait() }()
	for {
		select {
		case status := <-waited:
			<-printed
			return status, ""
		case frame, open := <-c.input:
			if !open || frame.End {
				terminal.Hangup()
				status := <-waited
				return status, ""
			}
			switch {
			case frame.Size != nil:
				if err := terminal.Resize(frame.Size.Cols, frame.Size.Rows); err != nil {
					c.logf("the terminal could not be resized: %v", err)
				}
			case len(frame.Input) > 0:
				if _, err := terminal.Write(frame.Input); err != nil {
					c.logf("what was typed could not reach the shell: %v", err)
				}
			}
		case <-ctx.Done():
			// Ended here, not by the shell: its status says it was lost, so the window shows why.
			terminal.Hangup()
			<-waited
			return StatusLost, c.out.lostCause()
		}
	}
}

// watch sends a picture of the desktop each PictureEvery while the session is open, and the person's events
// while they hold control.
func (c *session) watch(ctx context.Context) (int, string) {
	desktop := c.owner.Desktop
	var hands Hands
	var stopped <-chan error
	defer func() {
		if hands != nil {
			hands.Release()
		}
	}()
	changed, stopWatching := desktop.Watch()
	defer stopWatching()
	view := ViewDesktop
	// A refusal says the person does not hold control (Symphony lets it go); a notice changes nothing. Pictures the
	// desktop cannot give are told with every state until one comes.
	var noPicture string
	tell := func(refusal, notice string) {
		if notice == "" {
			notice = noPicture
		}
		c.out.desktop(channel.SessionDesktop{RunWaiting: hands != nil && desktop.RunWaiting(), Controlled: hands != nil, Refusal: refusal, Notice: notice})
	}
	picture := func() {
		failure := ""
		if err := c.picture(ctx, view); err != nil {
			failure = "No picture of the desktop: " + err.Error()
		}
		if failure != noPicture {
			noPicture = failure
			tell("", "")
		}
	}
	// The hands stopped taking events: they are given back, and the person told why.
	letGo := func(why error) {
		c.logf("the person's input stopped: %v", why)
		hands.Release()
		hands, stopped = nil, nil
		tell("The desktop stopped taking your input: "+why.Error(), "")
	}
	ticker := time.NewTicker(c.owner.pictureEvery())
	defer ticker.Stop()
	picture()
	for {
		select {
		case <-ticker.C:
			picture()
		case <-changed:
			tell("", "")
		case why := <-stopped:
			letGo(why)
		case frame, open := <-c.input:
			if !open || frame.End {
				return 0, ""
			}
			switch {
			case frame.View == ViewApp && hands != nil:
				// The person's pointer is placed on the whole desktop: it shows while they hold it.
				tell("", "While you control the desktop, the window shows all of it.")
			case frame.View == ViewDesktop || frame.View == ViewApp:
				view = frame.View
				picture()
			case frame.Control == "take" && hands == nil:
				taken, err := desktop.TakeControl(ctx)
				if err != nil {
					// The person is told why, in the window they asked from.
					c.logf("could not take control: %v", err)
					tell(err.Error(), "")
					continue
				}
				hands, stopped = taken, taken.Stopped()
				if view != ViewDesktop {
					view = ViewDesktop
					picture()
				}
				tell("", "")
			case frame.Control == "release" && hands != nil:
				hands.Release()
				hands, stopped = nil, nil
				tell("", "")
			case len(frame.Event) > 0 && hands != nil:
				if err := hands.Send(frame.Event); err != nil {
					letGo(err)
				}
			}
		case <-ctx.Done():
			return StatusLost, c.out.lostCause()
		}
	}
}

func (c *session) picture(ctx context.Context, view string) error {
	picture, err := c.owner.Desktop.Picture(ctx, view)
	if err != nil {
		c.logf("no picture of the desktop: %v", err)
		return err
	}
	c.out.picture(picture)
	return nil
}

func (c *session) logf(format string, args ...any) {
	c.owner.logf("session %s: "+format, append([]any{c.id}, args...)...)
}

// Channel is the agent channel as a session's Symphony.
type Channel struct{ Client *channel.Client }

// SessionInput opens the session's input (channel.Client.SessionInput).
func (c Channel) SessionInput(ctx context.Context, sessionID string) (InputStream, error) {
	stream, err := c.Client.SessionInput(ctx, sessionID)
	if err != nil {
		return nil, err
	}
	return stream, nil
}

// SendSessionOutput gives Symphony what the session put out (channel.Client.SendSessionOutput).
func (c Channel) SendSessionOutput(ctx context.Context, sessionID string, frames []channel.SessionOutput) error {
	return c.Client.SendSessionOutput(ctx, sessionID, frames)
}
