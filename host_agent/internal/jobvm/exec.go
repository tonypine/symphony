package jobvm

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

// Runner runs one program with its arguments and, when stdin is not nil, that on its standard input; it answers the
// program's output. Every program a job VM's life takes (tart, launchctl, hdiutil, diskutil) goes through it, so tests
// read the command lines a fake runner was given and nothing here starts a VM on the machine that runs the tests.
type Runner interface {
	Run(ctx context.Context, stdin io.Reader, program string, args ...string) (string, error)
}

// Exec runs programs on this Mac.
type Exec struct{}

// failedOutputTail is how much of a failed program's output its error keeps, from the end.
const failedOutputTail = 3000

// OutputLimit is the most of a program's output Run keeps: a job VM's commands print what a job may have written, and a job
// can write without end.
const OutputLimit = 1 << 20

// Run runs program and answers its output; one that fails answers an error with its first arguments, its exit and the
// end of what it printed. The rest of its command line is never in the error: a script's arguments may be long. One that
// prints more than OutputLimit is stopped, and fails saying so.
func (Exec) Run(ctx context.Context, stdin io.Reader, program string, args ...string) (string, error) {
	command := exec.CommandContext(ctx, program, args...)
	command.Stdin = stdin
	output := &capped{limit: OutputLimit}
	command.Stdout, command.Stderr = output, output
	// What it started may keep its output open past its end.
	command.WaitDelay = 5 * time.Second
	err := command.Run()
	name := filepath.Base(program) + " " + strings.Join(args[:min(len(args), 2)], " ")
	if output.over {
		return output.String(), fmt.Errorf("%s printed more than %d bytes, and was stopped", name, OutputLimit)
	}
	if err != nil {
		return output.String(), fmt.Errorf("%s: %w: %s", name, err, tail(output.String(), failedOutputTail))
	}
	return output.String(), nil
}

// capped keeps what is written to it up to limit; a write past it fails, which stops the program that writes.
type capped struct {
	strings.Builder
	limit int
	over  bool
}

func (c *capped) Write(data []byte) (int, error) {
	if c.Len()+len(data) > c.limit {
		c.over = true
		return 0, errors.New("past the output limit")
	}
	return c.Builder.Write(data)
}

func tail(text string, size int) string {
	text = strings.TrimSpace(text)
	if len(text) > size {
		return text[len(text)-size:]
	}
	return text
}
