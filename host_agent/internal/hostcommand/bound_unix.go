//go:build unix

package hostcommand

import (
	"errors"
	"os"
	"os/exec"
	"os/signal"
	"syscall"
	"time"
)

// Bound is the agent's BoundSubcommand, `<running file> <bound> <program> [arguments...]`: it runs the
// program with its own streams, in its own process group, and returns its exit status. A program still
// running after bound is killed with the whole group, this process included. Once the program ended,
// or is killed, the running file goes.
//
// A command is started through it, so its limit holds with no agent alive to keep it, and what a
// command that ended left running is not touched, by the limit or by the agent's next start.
func Bound(args []string) int {
	if len(args) < 3 {
		return StatusNotStarted
	}
	running, program := args[0], args[2:]
	bound, err := time.ParseDuration(args[1])
	if err != nil {
		return StatusNotStarted
	}
	// What ends the group is the program's to answer. Caught and not ignored, which it would inherit.
	signal.Notify(make(chan os.Signal, 1))
	command := exec.Command(program[0], program[1:]...)
	command.Stdin, command.Stdout, command.Stderr = os.Stdin, os.Stdout, os.Stderr
	if err := command.Start(); err != nil {
		os.Stderr.WriteString(err.Error() + "\n")
		_ = os.Remove(running)
		return StatusNotStarted
	}
	// The streams are the program's alone: one it closes is closed.
	for _, stream := range []*os.File{os.Stdin, os.Stdout, os.Stderr} {
		_ = stream.Close()
	}
	limit := time.AfterFunc(bound, func() {
		_ = os.Remove(running)
		_ = syscall.Kill(0, syscall.SIGKILL)
	})
	err = command.Wait()
	// From here on the group is only what the program left running.
	limit.Stop()
	_ = os.Remove(running)
	return exitStatus(err)
}

// pipeBytes is the most a Linux pipe holds, unless root raised its limit.
const pipeBytes = 1 << 20

// readWaiting puts what pipe holds now in output, without waiting for more.
func readWaiting(pipe *os.File, stream string, output *outbox, buffer []byte) {
	raw, err := pipe.SyscallConn()
	if err != nil {
		return
	}
	// The deadline that ended a read before this one would refuse it.
	_ = pipe.SetReadDeadline(time.Time{})
	for taken := 0; taken < pipeBytes; {
		var n int
		var failed error
		err := raw.Read(func(fd uintptr) bool {
			n, failed = syscall.Read(int(fd), buffer)
			return true
		})
		if errors.Is(failed, syscall.EINTR) {
			continue
		}
		if err != nil || failed != nil || n <= 0 {
			return
		}
		output.put(stream, buffer[:n])
		taken += n
	}
}
