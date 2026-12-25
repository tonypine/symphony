// Package reconnect is how the agent's HTTP clients leave a connection that stopped answering. HTTP/2 sends every request
// to Symphony over one connection, and Go keeps that connection as long as anything on it lives: a request that ends at
// its deadline is no reason for it to open another. One that carries the command stream's keep-alives and answers no new
// request (a proxy between the two that lost its way) then swallows every report until Symphony restarts.
package reconnect

import (
	"context"
	"errors"
	"io"
	"net/http"
	"sync"
)

// Transport is an http.RoundTripper whose requests leave a connection a request failed on: the next one goes over a new
// connection, and those that still run on the old one are left to end there. A request its caller gave up
// (context.Canceled) says nothing of the connection.
type Transport struct {
	base    *http.Transport
	mu      sync.Mutex
	current *http.Transport
}

// NewTransport is a Transport with base's settings and connections of its own, shared with no other client.
func NewTransport(base *http.Transport) *Transport {
	return &Transport{base: base, current: base.Clone()}
}

// RoundTrip sends the request over the current connections.
func (t *Transport) RoundTrip(request *http.Request) (*http.Response, error) {
	t.mu.Lock()
	current := t.current
	t.mu.Unlock()
	failed := func(err error) {
		if err != nil && !errors.Is(err, io.EOF) && !errors.Is(context.Cause(request.Context()), context.Canceled) {
			t.leave(current)
		}
	}
	response, err := current.RoundTrip(request)
	if err != nil {
		failed(err)
		return nil, err
	}
	response.Body = &watchedBody{ReadCloser: response.Body, failed: failed}
	return response, nil
}

// CloseIdleConnections closes the connections no request uses, as http.Client.CloseIdleConnections asks.
func (t *Transport) CloseIdleConnections() {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.current.CloseIdleConnections()
}

// leave has the next request go over new connections, unless an earlier failure did already.
func (t *Transport) leave(failing *http.Transport) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.current != failing {
		return
	}
	t.current = t.base.Clone()
	failing.CloseIdleConnections()
}

// watchedBody tells of an answer that broke off.
type watchedBody struct {
	io.ReadCloser
	failed func(error)
}

func (b *watchedBody) Read(buffer []byte) (int, error) {
	n, err := b.ReadCloser.Read(buffer)
	if err != nil {
		b.failed(err)
	}
	return n, err
}
