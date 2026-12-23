package guest

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os/exec"
	"strings"
	"sync"
	"time"
)

// Bridge carries one connection between in and out and the Unix socket at path, until the socket's side ends: what
// runs in the VM for each connection the Mac makes (Dial).
func Bridge(path string, in io.Reader, out io.Writer) error {
	connection, err := net.Dial("unix", path)
	if err != nil {
		return err
	}
	defer connection.Close()
	go func() {
		_, _ = io.Copy(connection, in)
		// The Mac ended its side: the server reads the end, and may still answer.
		_ = connection.(*net.UnixConn).CloseWrite()
	}()
	_, err = io.Copy(out, connection)
	return err
}

// Dial connects through a program that carries a connection on its standard input and output (`tart exec -i <vm> ...
// Bridge`). Closing the connection ends the program. ctx bounds nothing once it is answered.
func Dial(ctx context.Context, program string, args ...string) (net.Conn, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	command := exec.Command(program, args...)
	in, err := command.StdinPipe()
	if err != nil {
		return nil, err
	}
	out, err := command.StdoutPipe()
	if err != nil {
		return nil, err
	}
	said := &lastWords{}
	command.Stderr = said
	command.WaitDelay = time.Second
	if err := command.Start(); err != nil {
		return nil, err
	}
	return &programConn{command: command, in: in, out: out, said: said}, nil
}

// lastWords keeps the start of what a program says on its standard error.
type lastWords struct {
	mu   sync.Mutex
	text strings.Builder
}

func (l *lastWords) Write(data []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if room := 2000 - l.text.Len(); room > 0 {
		l.text.Write(data[:min(room, len(data))])
	}
	return len(data), nil
}

func (l *lastWords) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return strings.TrimSpace(l.text.String())
}

type programConn struct {
	command *exec.Cmd
	in      io.WriteCloser
	out     io.ReadCloser
	said    *lastWords
	once    sync.Once
	waited  error
}

func (c *programConn) end() error {
	c.once.Do(func() { c.waited = c.command.Wait() })
	return c.waited
}

// Read reads what the VM says; at its end, a program that failed says why in place of a bare end.
func (c *programConn) Read(data []byte) (int, error) {
	n, err := c.out.Read(data)
	if n == 0 && err != nil {
		if failed := c.end(); failed != nil && errors.Is(err, io.EOF) {
			return 0, fmt.Errorf("%w: %s", failed, c.said)
		}
	}
	return n, err
}

func (c *programConn) Write(data []byte) (int, error) { return c.in.Write(data) }

func (c *programConn) Close() error {
	_ = c.in.Close()
	_ = c.command.Process.Kill()
	go c.end()
	return nil
}

type vmAddress struct{}

func (vmAddress) Network() string { return "vm" }
func (vmAddress) String() string  { return "vm" }

func (*programConn) LocalAddr() net.Addr  { return vmAddress{} }
func (*programConn) RemoteAddr() net.Addr { return vmAddress{} }

// A pipe to a program has no deadline of its own: a call's context, whose end closes the connection, bounds it.
func (*programConn) SetDeadline(time.Time) error      { return nil }
func (*programConn) SetReadDeadline(time.Time) error  { return nil }
func (*programConn) SetWriteDeadline(time.Time) error { return nil }
