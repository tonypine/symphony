// Package vmsessioncli is the person's end of a shell on a VM (`symphony vm shell <vm>`): it opens the session
// at Symphony's control API with this terminal's size, puts the terminal in raw mode, sends what is typed and
// each new size (SIGWINCH), and writes what the shell prints, until the shell ends. The launcher runs it
// (`symphony-agent carry-vm-session`) with the person's own terminal. Symphony records the session.
package vmsessioncli

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync/atomic"
	"time"
)

// StatusLost is the exit status of a session that ended without its shell's.
const StatusLost = 255

// Session is what the launcher's folder says: where Symphony is, the file its control token is in
// (SYMPHONY_CONTROL_TOKEN wins, as for the CLI), the VM and who opens the shell.
type Session struct {
	ControlURL string `json:"control_url"`
	TokenFile  string `json:"token_file"`
	VM         string `json:"vm"`
	Person     string `json:"person"`
}

// ReadSession is the Session in the file at path.
func ReadSession(path string) (Session, error) {
	var session Session
	data, err := os.ReadFile(path)
	if err != nil {
		return session, err
	}
	return session, json.Unmarshal(data, &session)
}

// Terminal is the person's terminal: its size, raw mode, and its resizes.
type Terminal interface {
	Size() (cols, rows int)
	// Raw puts it in raw mode and answers how to put it back.
	Raw() (restore func(), err error)
	// Resized is told each time its size changes.
	Resized() <-chan struct{}
}

type carrier struct {
	session Session
	token   string
	http    *http.Client
	stream  *http.Client
	id      string
	// inputLost is why what is typed could not reach Symphony, once it could not: the shell is then ended.
	inputLost atomic.Value
	// busyWait is how long a write Symphony was too busy for waits before it is sent again.
	busyWait time.Duration
}

// busyTries is how many times a write Symphony was too busy for is sent.
const busyTries = 5

// Carry opens the shell and carries it until it ends: the exit status to end with, and what to tell the person
// when it did not end by itself.
func Carry(ctx context.Context, session Session, terminal Terminal, stdin io.Reader, stdout io.Writer) (int, string) {
	c := &carrier{
		session: session, token: os.Getenv("SYMPHONY_CONTROL_TOKEN"), http: &http.Client{Timeout: 30 * time.Second}, stream: &http.Client{},
		busyWait: 200 * time.Millisecond,
	}
	if c.token == "" {
		token, err := os.ReadFile(session.TokenFile)
		if err != nil {
			return StatusLost, "Symphony's control token could not be read: " + err.Error()
		}
		c.token = strings.TrimSpace(string(token))
	}
	cols, rows := terminal.Size()
	var opened struct {
		SessionID string `json:"session_id"`
		Name      string `json:"name"`
	}
	asked := map[string]any{"vm": session.VM, "kind": "shell", "cols": cols, "rows": rows, "person": session.Person}
	if err := c.post(ctx, "", asked, &opened); err != nil {
		return StatusLost, "The shell could not be opened: " + err.Error()
	}
	c.id = opened.SessionID
	output, err := c.follow(ctx)
	if err != nil {
		return StatusLost, "The shell's output could not be read: " + err.Error()
	}
	defer output.Close()
	restore, err := terminal.Raw()
	if err == nil {
		defer restore()
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	go c.sendInput(ctx, stdin)
	go c.sendSizes(ctx, terminal)
	status, why := c.print(output, stdout)
	if lost, _ := c.inputLost.Load().(string); lost != "" {
		return StatusLost, "\r\nWhat you typed could not reach Symphony (" + lost + "): the shell is ended."
	}
	return status, why
}

func (c *carrier) address(part string) string {
	address := strings.TrimRight(c.session.ControlURL, "/") + "/api/v1/control/infrastructure/sessions"
	if c.id == "" {
		return address
	}
	return address + "/" + url.PathEscape(c.id) + "/" + part
}

func (c *carrier) post(ctx context.Context, part string, body, answer any) error {
	encoded, _ := json.Marshal(body)
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, c.address(part), bytes.NewReader(encoded))
	if err != nil {
		return err
	}
	request.Header.Set("Authorization", "Bearer "+c.token)
	request.Header.Set("Content-Type", "application/json")
	response, err := c.http.Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	data, _ := io.ReadAll(io.LimitReader(response.Body, 1<<20))
	if response.StatusCode/100 != 2 {
		return refusal(response.StatusCode, data)
	}
	if answer == nil {
		return nil
	}
	return json.Unmarshal(data, answer)
}

// busy is Symphony's answer that it was too busy for a write: it is sent again.
type busy struct{ error }

// postAgain posts as post does, sending it again while Symphony answers it is busy.
func (c *carrier) postAgain(ctx context.Context, part string, body any) error {
	var err error
	for try := 1; try <= busyTries; try++ {
		if err = c.post(ctx, part, body, nil); !errors.As(err, &busy{}) {
			return err
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(time.Duration(try) * c.busyWait):
		}
	}
	return err
}

func refusal(status int, data []byte) error {
	var answer struct {
		Error struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	refused := fmt.Errorf("Symphony answered %d", status)
	if json.Unmarshal(data, &answer) == nil && answer.Error.Message != "" {
		refused = errors.New(answer.Error.Message)
	}
	if status == http.StatusServiceUnavailable {
		return busy{refused}
	}
	return refused
}

func (c *carrier) follow(ctx context.Context) (io.ReadCloser, error) {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, c.address("output"), nil)
	if err != nil {
		return nil, err
	}
	request.Header.Set("Authorization", "Bearer "+c.token)
	response, err := c.stream.Do(request)
	if err != nil {
		return nil, err
	}
	if response.StatusCode/100 != 2 {
		defer response.Body.Close()
		data, _ := io.ReadAll(io.LimitReader(response.Body, 1<<20))
		return nil, refusal(response.StatusCode, data)
	}
	return response.Body, nil
}

// frame is one of what the session put out, as the person reads it.
type frame struct {
	Output []byte `json:"output"`
	Ended  *struct {
		ExitStatus int    `json:"exit_status"`
		Cause      string `json:"cause"`
	} `json:"ended"`
}

// print writes what the shell prints until its end.
func (c *carrier) print(output io.Reader, stdout io.Writer) (int, string) {
	lines := bufio.NewReaderSize(output, 1<<20)
	decoder := json.NewDecoder(lines)
	for {
		var got frame
		if err := decoder.Decode(&got); err != nil {
			return StatusLost, "\r\nThe connection to Symphony was lost: the shell is ended."
		}
		if len(got.Output) > 0 {
			_, _ = stdout.Write(got.Output)
		}
		if got.Ended != nil {
			if got.Ended.ExitStatus == StatusLost && got.Ended.Cause != "" {
				return got.Ended.ExitStatus, "\r\n" + got.Ended.Cause
			}
			return got.Ended.ExitStatus, ""
		}
	}
}

func (c *carrier) sendInput(ctx context.Context, stdin io.Reader) {
	buffer := make([]byte, 32<<10)
	for {
		count, err := stdin.Read(buffer)
		if count > 0 {
			if lost := c.postAgain(ctx, "input", map[string][]byte{"input": buffer[:count]}); lost != nil {
				if ctx.Err() != nil {
					return
				}
				// Typing on that goes nowhere: the shell is ended, and the person told why.
				c.inputLost.Store(lost.Error())
				_ = c.post(context.WithoutCancel(ctx), "end", map[string]any{}, nil)
				return
			}
		}
		if err != nil {
			// The end of what is typed is the person's end: the shell is ended.
			_ = c.post(context.WithoutCancel(ctx), "end", map[string]any{}, nil)
			return
		}
	}
}

func (c *carrier) sendSizes(ctx context.Context, terminal Terminal) {
	for {
		select {
		case <-ctx.Done():
			return
		case <-terminal.Resized():
			cols, rows := terminal.Size()
			_ = c.postAgain(ctx, "input", map[string]any{"size": map[string]int{"cols": cols, "rows": rows}})
		}
	}
}
