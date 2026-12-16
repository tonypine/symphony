// Package hostcommandcli is the person's end of a command on a Linux host (`symphony host ssh <host>
// -- <command>`): their standard input to Symphony's control API, the command's output and errors to
// their own, and its exit status. The launcher runs it (`symphony-agent carry-host-command`) with the
// person's own streams, once Symphony started the command (SymphonyElixir.HostSsh).
//
// Input goes as it comes, a line typed or a piece from a pipe, and no more is read while Symphony has
// no room for it. Each request may be sent again, and is while Symphony does not answer, for as long as
// it waits for a person's end before it has the command stopped. One of them only says this end is
// there, so output read slowly (a pager) ends nothing.
package hostcommandcli

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
)

// The exit statuses that are not the command's own.
const (
	StatusLost   = 255
	StatusClosed = 141 // the reader of the output went away: as SIGPIPE ends a command
)

const (
	pieceBytes     = 512 << 10
	requestTimeout = 30 * time.Second
)

// Session is what the launcher's folder says of the command: where Symphony is, the file its control
// token is in (SYMPHONY_CONTROL_TOKEN wins, as for the CLI) and the session Symphony started.
type Session struct {
	ControlURL string `json:"control_url"`
	TokenFile  string `json:"token_file"`
	SessionID  string `json:"session_id"`
	// GiveUpAfter is how long Symphony may not answer; zero, 15 s: what it waits for this end.
	GiveUpAfter time.Duration `json:"-"`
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

type carrier struct {
	session Session
	token   string
	http    *http.Client
	mu      sync.Mutex
	heard   time.Time
}

// refused is an answer of Symphony that is not the one asked for.
type refused struct {
	status        int
	code, message string
}

func (r *refused) Error() string {
	if r.message != "" {
		return r.message
	}
	return fmt.Sprintf("it answered %d", r.status)
}

type piece struct {
	Number int64  `json:"number"`
	Stream string `json:"stream"`
	Data   []byte `json:"data"`
}

type output struct {
	Pieces []piece `json:"pieces"`
	Ending *struct {
		ExitStatus int     `json:"exit_status"`
		Cause      *string `json:"cause"`
	} `json:"ending"`
}

// Carry carries the session's streams until its command ended: the exit status to end with, and what to
// tell the person when the command did not end by itself.
func Carry(ctx context.Context, session Session, stdin io.Reader, stdout, stderr io.Writer) (int, string) {
	if session.GiveUpAfter == 0 {
		session.GiveUpAfter = 15 * time.Second
	}
	c := &carrier{session: session, token: os.Getenv("SYMPHONY_CONTROL_TOKEN"), http: &http.Client{Timeout: requestTimeout}, heard: time.Now()}
	if c.token == "" {
		token, err := os.ReadFile(session.TokenFile)
		if err != nil {
			return StatusLost, "Symphony's control token could not be read: " + err.Error()
		}
		c.token = strings.TrimSpace(string(token))
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	type result struct {
		status int
		why    string
	}
	results := make(chan result, 2)
	go c.keepAlive(ctx)
	go func() {
		if err := c.sendInput(ctx, stdin); err != nil {
			results <- result{StatusLost, "The command's input could not be sent: " + err.Error() + " The command is stopped; it may have done part of its work."}
		}
	}()
	go func() {
		status, why := c.writeOutput(ctx, stdout, stderr)
		results <- result{status, why}
	}()
	ended := <-results
	return ended.status, ended.why
}

func (c *carrier) keepAlive(ctx context.Context) {
	for {
		_ = c.ask(ctx, http.MethodPost, "keep_alive", struct{}{}, nil)
		select {
		case <-ctx.Done():
			return
		case <-time.After(c.session.GiveUpAfter / 5):
		}
	}
}

// sendInput sends what stdin has as it has it, until its end or until the command takes no more. A
// session Symphony no longer has, or a Symphony that is gone, is writeOutput's to tell.
func (c *carrier) sendInput(ctx context.Context, stdin io.Reader) error {
	buffer := make([]byte, pieceBytes)
	var offset int64
	for {
		n, readErr := stdin.Read(buffer)
		if n == 0 && readErr == nil {
			continue
		}
		body := struct {
			Offset int64  `json:"offset"`
			Data   []byte `json:"data"`
			Last   bool   `json:"last"`
		}{offset, buffer[:n], readErr != nil}
		err := c.persist(ctx, http.MethodPost, "input", body, nil)
		var answer *refused
		// No answer, or one that is not Symphony's (a proxy's): writeOutput ends the command's carrying
		// when Symphony stays away, and the input goes on when it is back.
		for err != nil && (!errors.As(err, &answer) || answer.code == "") {
			select {
			case <-ctx.Done():
				return nil
			case <-time.After(c.session.GiveUpAfter / 4):
			}
			answer = nil
			err = c.persist(ctx, http.MethodPost, "input", body, nil)
		}
		switch {
		case err == nil:
		case answer.code == "ended" || answer.code == "not_found":
			return nil
		default:
			return err
		}
		if readErr != nil {
			return nil
		}
		offset += int64(n)
	}
}

func (c *carrier) writeOutput(ctx context.Context, stdout, stderr io.Writer) (int, string) {
	var taken int64
	for {
		var next output
		if err := c.persist(ctx, http.MethodGet, "output?after="+strconv.FormatInt(taken, 10), nil, &next); err != nil {
			var answer *refused
			const unknown = " The host's agent ends the command, so it may have done part of its work. It is not run again."
			if errors.As(err, &answer) && answer.code == "not_found" {
				return StatusLost, "Symphony restarted while the command ran and no longer carries it." + unknown
			}
			return StatusLost, "Symphony stopped answering while the command ran: " + err.Error() + "." + unknown
		}
		for _, piece := range next.Pieces {
			stream := stdout
			if piece.Stream == "stderr" {
				stream = stderr
			}
			if _, err := stream.Write(piece.Data); err != nil {
				return StatusClosed, ""
			}
			taken = piece.Number
		}
		if next.Ending != nil {
			if next.Ending.Cause != nil {
				return next.Ending.ExitStatus, *next.Ending.Cause
			}
			return next.Ending.ExitStatus, ""
		}
	}
}

// persist asks until Symphony answers: again at once while it is busy or has no room (503), and every
// half second while it does not answer, or something between answers for it, until it has answered none
// of this command's requests for GiveUpAfter. Any other refusal is final.
func (c *carrier) persist(ctx context.Context, method, part string, body, answer any) error {
	for {
		err := c.ask(ctx, method, part, body, answer)
		if err == nil || ctx.Err() != nil {
			return err
		}
		wait := min(500*time.Millisecond, c.session.GiveUpAfter/4)
		var refusal *refused
		if errors.As(err, &refusal) && refusal.code != "" {
			if refusal.status != http.StatusServiceUnavailable {
				return err
			}
			wait = min(wait, 50*time.Millisecond)
		} else if c.silent() > c.session.GiveUpAfter {
			return err
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(wait):
		}
	}
}

func (c *carrier) silent() time.Duration {
	c.mu.Lock()
	defer c.mu.Unlock()
	return time.Since(c.heard)
}

func (c *carrier) ask(ctx context.Context, method, part string, body, answer any) error {
	asked := time.Now()
	var encoded io.Reader
	if body != nil {
		data, err := json.Marshal(body)
		if err != nil {
			return err
		}
		encoded = bytes.NewReader(data)
	}
	address := strings.TrimRight(c.session.ControlURL, "/") + "/api/v1/control/infrastructure/hosts/ssh_sessions/" + url.PathEscape(c.session.SessionID) + "/" + part
	request, err := http.NewRequestWithContext(ctx, method, address, encoded)
	if err != nil {
		return err
	}
	request.Header.Set("Authorization", "Bearer "+c.token)
	request.Header.Set("Content-Type", "application/json")
	response, err := c.http.Do(request)
	if err != nil {
		var failed *url.Error
		if errors.As(err, &failed) {
			return failed.Err
		}
		return err
	}
	defer response.Body.Close()
	data, err := io.ReadAll(response.Body)
	if err != nil {
		return err
	}
	if response.StatusCode != http.StatusOK {
		var body struct {
			Error struct{ Code, Message string }
		}
		_ = json.Unmarshal(data, &body)
		if body.Error.Code != "" {
			c.answered(asked)
		}
		return &refused{response.StatusCode, body.Error.Code, body.Error.Message}
	}
	c.answered(asked)
	if answer == nil {
		return nil
	}
	return json.Unmarshal(data, answer)
}

func (c *carrier) answered(at time.Time) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if at.After(c.heard) {
		c.heard = at
	}
}
