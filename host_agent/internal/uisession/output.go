package uisession

import (
	"errors"
	"io"
	"os"
	"os/exec"
	"sync/atomic"
	"time"
)

// OutputDrainGrace is how long an adapter's stdout stays open for reading after its process ended,
// when something it started keeps the pipe's write end open: the relay reads to the end within it.
var OutputDrainGrace = time.Second

// AdapterOutput is the pipe a launcher gives an adapter's command as its stdout, in place of
// exec.Cmd.StdoutPipe, whose read end Wait closes as soon as the process ends: the relay may still
// be reading the adapter's last lines then, and it would lose them and take the session for ended
// by the relay, sending no EndedMethod line. Here the read end gives every byte the adapter wrote,
// then EOF once every writer closed it, and is closed only OutputDrainGrace after the process ended.
// That close, when something the adapter started still holds the write end, reads as EOF too: the
// adapter ended its session all the same (the relay then sends EndedMethod).
//
// On Windows the read end is not pollable, so the close does not end a read in progress there; the
// Linux docker launcher's docker.exe on a Windows host exits, which closes the pipe, so none waits.
type AdapterOutput struct {
	read, write *os.File
	// drained: the grace close has fired.
	drained atomic.Bool
}

// NewAdapterOutput makes the pipe and sets it as command's stdout; call it before Start.
func NewAdapterOutput(command *exec.Cmd) (*AdapterOutput, error) {
	read, write, err := os.Pipe()
	if err != nil {
		return nil, err
	}
	command.Stdout = write
	return &AdapterOutput{read: read, write: write}, nil
}

// Reader is the adapter's stdout, the Process's Stdout: a read the grace close ended is EOF.
func (o *AdapterOutput) Reader() io.Reader { return drainedReader{o} }

type drainedReader struct{ output *AdapterOutput }

func (r drainedReader) Read(p []byte) (int, error) {
	n, err := r.output.read.Read(p)
	if err != nil && errors.Is(err, os.ErrClosed) && r.output.drained.Load() {
		return n, io.EOF
	}
	return n, err
}

// Started closes this process's copy of the write end, once command started (startErr nil) or
// failed to start: then the read end is closed too.
func (o *AdapterOutput) Started(startErr error) {
	_ = o.write.Close()
	if startErr != nil {
		_ = o.read.Close()
	}
}

// Ended closes the read end OutputDrainGrace from now; call it once the process's Wait returned.
func (o *AdapterOutput) Ended() {
	time.AfterFunc(OutputDrainGrace, func() {
		o.drained.Store(true)
		_ = o.read.Close()
	})
}
