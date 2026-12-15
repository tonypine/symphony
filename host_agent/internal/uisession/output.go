package uisession

import (
	"io"
	"os"
	"os/exec"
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
type AdapterOutput struct {
	read, write *os.File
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

// Reader is the adapter's stdout, the Process's Stdout.
func (o *AdapterOutput) Reader() io.Reader { return o.read }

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
	time.AfterFunc(OutputDrainGrace, func() { _ = o.read.Close() })
}
