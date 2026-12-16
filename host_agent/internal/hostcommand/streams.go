package hostcommand

import (
	"os"
	"os/exec"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
)

// pieceBytes is the most output one request carries, and waitingBytes the most that waits for its
// request: past it the command's own writes wait.
const (
	pieceBytes   = 512 << 10
	waitingBytes = 2 * pieceBytes
)

// pipes are the agent's ends of the command's standard streams.
type pipes struct {
	input, stdout, stderr *os.File
	child                 []*os.File
}

// pipesOf gives command pipes of the agent's own: exec's would be closed, output and all, as soon as
// the command ends.
func pipesOf(command *exec.Cmd) (*pipes, error) {
	p := &pipes{}
	var files [6]*os.File
	for i := 0; i < len(files); i += 2 {
		read, write, err := os.Pipe()
		if err != nil {
			p.close()
			return nil, err
		}
		files[i], files[i+1] = read, write
		switch i {
		case 0:
			p.input, command.Stdin = write, read
			p.child = append(p.child, read)
		case 2:
			p.stdout, command.Stdout = read, write
			p.child = append(p.child, write)
		case 4:
			p.stderr, command.Stderr = read, write
			p.child = append(p.child, write)
		}
	}
	return p, nil
}

func (p *pipes) closeChildSide() {
	for _, file := range p.child {
		_ = file.Close()
	}
}

func (p *pipes) close() {
	p.closeChildSide()
	for _, file := range []*os.File{p.input, p.stdout, p.stderr} {
		if file != nil {
			_ = file.Close()
		}
	}
}

// readOutput puts what pipe gives in output until its end. Once the command ended, a pipe a process it
// left behind holds open is read until it gives nothing for drainFor, and once cut closes only what it
// holds then: all the command wrote before it ended.
func readOutput(pipe *os.File, stream string, output *outbox, ended, cut <-chan struct{}, drainFor time.Duration) {
	buffer := make([]byte, 64<<10)
	for {
		if closed(cut) {
			readWaiting(pipe, stream, output, buffer)
			return
		}
		select {
		case <-ended:
			_ = pipe.SetReadDeadline(time.Now().Add(drainFor))
		default:
		}
		n, err := pipe.Read(buffer)
		output.put(stream, buffer[:n])
		if os.IsTimeout(err) && n == 0 && !closed(cut) {
			// The deadline set when the command ended passed while this reader waited for room: read
			// on with a fresh one, and stop only when that passes too.
			_ = pipe.SetReadDeadline(time.Now().Add(drainFor))
			if n, err = pipe.Read(buffer); n > 0 {
				output.put(stream, buffer[:n])
				continue
			}
		}
		if err != nil && !(os.IsTimeout(err) && closed(cut)) {
			return
		}
	}
}

func closed(done <-chan struct{}) bool {
	select {
	case <-done:
		return true
	default:
		return false
	}
}

// outbox is the output waiting to be sent, in the order it was read; writes next to each other on one
// stream go in one piece.
type outbox struct {
	mu        sync.Mutex
	changed   *sync.Cond
	pieces    []channel.HostCommandOutput
	bytes     int
	closed    bool
	discarded bool
}

func newOutbox() *outbox {
	o := &outbox{}
	o.changed = sync.NewCond(&o.mu)
	return o
}

// put waits for room, then keeps a copy of data.
func (o *outbox) put(stream string, data []byte) {
	if len(data) == 0 {
		return
	}
	o.mu.Lock()
	defer o.mu.Unlock()
	for o.bytes >= waitingBytes && !o.discarded {
		o.changed.Wait()
	}
	if o.discarded {
		return
	}
	if last := len(o.pieces) - 1; last >= 0 && o.pieces[last].Stream == stream && len(o.pieces[last].Data)+len(data) <= pieceBytes {
		o.pieces[last].Data = append(o.pieces[last].Data, data...)
	} else {
		o.pieces = append(o.pieces, channel.HostCommandOutput{Stream: stream, Data: append([]byte(nil), data...)})
	}
	o.bytes += len(data)
	o.changed.Broadcast()
}

// take is the next piece, waited for; false once the outbox is closed and empty.
func (o *outbox) take() (channel.HostCommandOutput, bool) {
	o.mu.Lock()
	defer o.mu.Unlock()
	for len(o.pieces) == 0 && !o.closed {
		o.changed.Wait()
	}
	if len(o.pieces) == 0 {
		return channel.HostCommandOutput{}, false
	}
	piece := o.pieces[0]
	o.pieces = o.pieces[1:]
	o.bytes -= len(piece.Data)
	o.changed.Broadcast()
	return piece, true
}

func (o *outbox) close() {
	o.mu.Lock()
	defer o.mu.Unlock()
	o.closed = true
	o.changed.Broadcast()
}

// discard drops what waits and what comes: the command is being ended.
func (o *outbox) discard() {
	o.mu.Lock()
	defer o.mu.Unlock()
	o.discarded, o.closed, o.pieces, o.bytes = true, true, nil, 0
	o.changed.Broadcast()
}
