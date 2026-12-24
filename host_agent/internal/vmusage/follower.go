package vmusage

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"os/exec"
	"strings"
	"sync"
	"time"
)

// ReadCommand is the command of the agent's program that prints a VM's readings, a line of JSON each, until its output is
// closed.
const ReadCommand = "read-usage"

// Print is ReadCommand: it writes each reading of the machine it runs on to out, and ends when one can't be written.
func Print(ctx context.Context, out io.Writer, logger *log.Logger) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	encoder := json.NewEncoder(out)
	var failure error
	Reader{Log: logger}.Run(ctx, func(reading Reading) {
		if err := encoder.Encode(reading); err != nil && failure == nil {
			failure = err
			cancel()
		}
	})
	return failure
}

// maxLine is the most of a line of a VM's reader that is read, and maxNamed the most processes one names.
const (
	maxLine  = 64 << 10
	maxNamed = 2 * othersNamed
)

// Stream runs program with arguments until ctx ends, and gives its output to read.
type Stream func(ctx context.Context, read func(io.Reader) error, program string, arguments ...string) error

// Follower reads the VMs a Mac runs, each by one reader that stays running in it: nothing is started for a reading.
type Follower struct {
	Recorder *Recorder
	// Stream runs a program on the Mac (Run).
	Stream Stream
	// StartAgainAfter is the wait before a reader that ended is started again.
	StartAgainAfter time.Duration
	Log             *log.Logger

	mu       sync.Mutex
	followed map[VM]*following
}

type following struct {
	stop  context.CancelFunc
	ended chan struct{}
}

// NewFollower keeps what it reads in recorder.
func NewFollower(recorder *Recorder, logger *log.Logger) *Follower {
	return &Follower{Recorder: recorder, Stream: Run, StartAgainAfter: startAgainAfter, Log: logger}
}

// Follow reads vm until Leave, by command, which runs ReadCommand in it. A VM that is followed already stays so.
func (f *Follower) Follow(vm VM, command ...string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if _, is := f.followed[vm]; is {
		return
	}
	ctx, stop := context.WithCancel(context.Background())
	one := &following{stop: stop, ended: make(chan struct{})}
	if f.followed == nil {
		f.followed = map[VM]*following{}
	}
	f.followed[vm] = one
	go func() {
		defer close(one.ended)
		f.read(ctx, vm, command)
	}()
}

// Leave ends the reading of vm, which stops or goes. What was read of it is kept.
func (f *Follower) Leave(vm VM) {
	f.mu.Lock()
	one, is := f.followed[vm]
	delete(f.followed, vm)
	f.mu.Unlock()
	if !is {
		return
	}
	one.stop()
	<-one.ended
	f.Recorder.End(vm)
}

func (f *Follower) read(ctx context.Context, vm VM, command []string) {
	keepRunning(ctx, f.Log, "the reader in "+vm.Name, f.StartAgainAfter, func() error {
		return f.Stream(ctx, func(output io.Reader) error { return f.take(vm, output) }, command[0], command[1:]...)
	})
}

// startAgainAfter is the wait before a program that ended by itself is started again.
const startAgainAfter = time.Minute

// keepRunning calls run, which runs the program called what, again each time it ends, until ctx ends. Why it ended is logged
// when it is not why it ended before.
func keepRunning(ctx context.Context, logger *log.Logger, what string, startAgainAfter time.Duration, run func() error) {
	said := ""
	for {
		err := run()
		if ctx.Err() != nil {
			return
		}
		if why := fmt.Sprint(err); why != said {
			said = why
			logger.Printf("vm usage: %s ended, and is started again each %s: %v", what, startAgainAfter, err)
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(startAgainAfter):
		}
	}
}

// take keeps what a VM's reader prints. A job is an administrator in its VM, so nothing of it is trusted: a line is bounded,
// one that is no reading is left out, and the recorder says when it was.
func (f *Follower) take(vm VM, output io.Reader) error {
	lines := bufio.NewScanner(output)
	lines.Buffer(make([]byte, 4096), maxLine)
	for lines.Scan() {
		var reading Reading
		if json.Unmarshal(lines.Bytes(), &reading) != nil || reading.Whole == nil && reading.Processes == nil {
			continue
		}
		if processes := reading.Processes; processes != nil {
			processes.OtherMost = processes.OtherMost[:min(maxNamed, len(processes.OtherMost))]
			for i := range processes.OtherMost {
				name := processes.OtherMost[i].Name
				processes.OtherMost[i].Name = strings.ToValidUTF8(name[:min(maxName, len(name))], "")
			}
		}
		f.Recorder.Take(vm, reading, time.Now())
	}
	return lines.Err()
}

// Run is Stream on this Mac.
func Run(ctx context.Context, read func(io.Reader) error, program string, arguments ...string) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	command := exec.CommandContext(ctx, program, arguments...)
	// What it started may keep its output open past its end.
	command.WaitDelay = 5 * time.Second
	var said lastWords
	command.Stderr = &said
	output, err := command.StdoutPipe()
	if err != nil {
		return err
	}
	if err := command.Start(); err != nil {
		return err
	}
	readErr := read(output)
	// It is stopped when it can't be read any more, not only when it ended.
	cancel()
	err = errors.Join(readErr, command.Wait())
	if said.Len() > 0 {
		err = errors.Join(err, errors.New("it said: "+strings.TrimSpace(said.String())))
	}
	return err
}

// lastWords keeps the end of what is written to it.
type lastWords struct{ bytes.Buffer }

const maxLastWords = 2000

func (l *lastWords) Write(data []byte) (int, error) {
	l.Buffer.Write(data)
	l.Next(max(0, l.Len()-maxLastWords))
	return len(data), nil
}
