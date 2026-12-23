package guest

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"

	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// answerLimit bounds what is read of an answer: what a VM says is what a ticket's code may have written.
const answerLimit = 1 << 20

// Client is the driver Server serves in a VM, called over connections Dial makes to its socket.
type Client struct {
	http *http.Client
}

// NewClient is the client of the VM dial connects to.
func NewClient(dial func(ctx context.Context) (net.Conn, error)) *Client {
	return &Client{http: &http.Client{Transport: &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) { return dial(ctx) },
	}}}
}

// Close ends the connections kept for the next call: a VM that shuts down keeps none.
func (c *Client) Close() { c.http.CloseIdleConnections() }

// Create makes or finds the sandbox of spec in the VM.
func (c *Client) Create(ctx context.Context, spec sandbox.Spec) (sandbox.Sandbox, error) {
	var box sandbox.Sandbox
	err := c.call(ctx, createPath, spec, &box)
	return box, err
}

// StartRunner starts start's runner in box. How it ends is AwaitRunnerEnd's to say: start.Ended is not told here.
func (c *Client) StartRunner(ctx context.Context, box sandbox.Sandbox, start sandbox.RunStart) error {
	return c.call(ctx, startPath, startRequest{
		Key: box.Key, Spec: start.Spec, Env: start.Env, RunnerTree: start.RunnerTree, ClaudeCodeVersion: start.ClaudeCodeVersion,
	}, nil)
}

// Deliver writes message to the control socket of box's runner.
func (c *Client) Deliver(ctx context.Context, box sandbox.Sandbox, message sandbox.ControlMessage) error {
	return c.call(ctx, deliverPath, deliverRequest{Key: box.Key, Message: message}, nil)
}

// Stop stops the run of box's runner.
func (c *Client) Stop(ctx context.Context, box sandbox.Sandbox) error {
	return c.call(ctx, stopPath, sandboxRequest{Key: box.Key}, nil)
}

// Remove removes box in the VM.
func (c *Client) Remove(ctx context.Context, box sandbox.Sandbox) error {
	return c.call(ctx, removePath, sandboxRequest{Key: box.Key}, nil)
}

// Health is the state of box in the VM.
func (c *Client) Health(ctx context.Context, box sandbox.Sandbox) (sandbox.State, error) {
	var answer healthAnswer
	if err := c.call(ctx, healthPath, sandboxRequest{Key: box.Key}, &answer); err != nil {
		return "", err
	}
	switch answer.State {
	case sandbox.StateMissing, sandbox.StateStopped, sandbox.StateIdle, sandbox.StateRunning:
		return answer.State, nil
	}
	return "", fmt.Errorf("the VM answered a state that is none: %.40q", string(answer.State))
}

// AwaitRunnerEnd waits for the end of box's last runner and answers how it ended; known is false when the VM's server
// never started one. A new agent calls it for a runner the one before it started.
func (c *Client) AwaitRunnerEnd(ctx context.Context, box sandbox.Sandbox) (end sandbox.RunnerEnd, known bool, err error) {
	var answer endAnswer
	err = c.call(ctx, endPath, sandboxRequest{Key: box.Key}, &answer)
	return answer.End, answer.Known, err
}

func (c *Client) call(ctx context.Context, path string, asked, answer any) error {
	body, err := json.Marshal(asked)
	if err != nil {
		return err
	}
	return c.post(ctx, path, bytes.NewReader(body), answer)
}

// SendRelease puts folder, a release of the Mac's cache, in the VM as name, unless the VM has it.
func (c *Client) SendRelease(ctx context.Context, name, folder string) error {
	var there hasAnswer
	if err := c.call(ctx, hasPath, releaseRequest{Name: name}, &there); err != nil || there.Has {
		return err
	}
	tarball, writer := io.Pipe()
	defer tarball.Close()
	go func() { writer.CloseWithError(runnerrelease.Pack(writer, folder)) }()
	return c.post(ctx, putPath+"?name="+url.QueryEscape(name), tarball, nil)
}

func (c *Client) post(ctx context.Context, path string, body io.Reader, answer any) error {
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://vm"+path, body)
	if err != nil {
		return err
	}
	response, err := c.send(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	said, err := readAnswer(response.Body)
	if err != nil {
		return err
	}
	if answer == nil {
		return nil
	}
	if err := json.Unmarshal(said, answer); err != nil {
		return fmt.Errorf("the ticket's VM answered no JSON: %w", err)
	}
	return nil
}

// send makes request; an answer that is not a success is why the VM refused.
func (c *Client) send(request *http.Request) (*http.Response, error) {
	request.Header.Set("Content-Type", "application/json")
	response, err := c.http.Do(request)
	if err != nil {
		return nil, fmt.Errorf("the ticket's VM does not answer: %w", err)
	}
	if response.StatusCode == http.StatusOK {
		return response, nil
	}
	defer response.Body.Close()
	said, err := readAnswer(response.Body)
	if err != nil {
		return nil, err
	}
	var why failure
	if json.Unmarshal(said, &why) != nil || why.Reason == "" {
		return nil, fmt.Errorf("the ticket's VM answered %s", response.Status)
	}
	if why.Runtime {
		return nil, &sandbox.RuntimeError{Reason: why.Reason}
	}
	return nil, errors.New(why.Reason)
}

func readAnswer(body io.Reader) ([]byte, error) {
	said, err := io.ReadAll(io.LimitReader(body, answerLimit+1))
	if err != nil {
		return nil, fmt.Errorf("the ticket's VM stopped answering: %w", err)
	}
	if len(said) > answerLimit {
		return nil, fmt.Errorf("the ticket's VM answered more than %d bytes", answerLimit)
	}
	return said, nil
}
