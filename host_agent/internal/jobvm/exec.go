package jobvm

import (
	"context"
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

// Run runs program and answers its output; one that fails answers an error with its first arguments, its exit and the
// end of what it printed. The rest of its command line is never in the error: a script's arguments may be long.
func (Exec) Run(ctx context.Context, stdin io.Reader, program string, args ...string) (string, error) {
	command := exec.CommandContext(ctx, program, args...)
	command.Stdin = stdin
	// What it started may keep its output open past its end.
	command.WaitDelay = 5 * time.Second
	output, err := command.CombinedOutput()
	if err != nil {
		return string(output), fmt.Errorf("%s %s: %w: %s", filepath.Base(program), strings.Join(args[:min(len(args), 2)], " "), err, tail(string(output), failedOutputTail))
	}
	return string(output), nil
}

func tail(text string, size int) string {
	text = strings.TrimSpace(text)
	if len(text) > size {
		return text[len(text)-size:]
	}
	return text
}
