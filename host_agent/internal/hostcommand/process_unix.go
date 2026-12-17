//go:build unix

package hostcommand

import (
	"errors"
	"os"
	"os/exec"
	"os/user"
	"runtime"
	"syscall"
)

// Supported says whether this host takes commands: a Linux host. A Mac's host VM has SSH.
const Supported = runtime.GOOS == "linux"

func inItsOwnGroup(command *exec.Cmd) { command.SysProcAttr = &syscall.SysProcAttr{Setpgid: true} }

// signalGroup sends the command's process group SIGTERM, or SIGKILL when kill.
func signalGroup(command *exec.Cmd, kill bool) {
	signal := syscall.SIGTERM
	if kill {
		signal = syscall.SIGKILL
	}
	_ = syscall.Kill(-command.Process.Pid, signal)
}

// endedBySignal says whether err is the end of a process that a signal ended.
func endedBySignal(err error) bool {
	var exit *exec.ExitError
	if !errors.As(err, &exit) {
		return false
	}
	status, ok := exit.Sys().(syscall.WaitStatus)
	return ok && status.Signaled()
}

// exitStatus is the status a shell gives a command that ended with err: its own, or 128 and the signal
// that ended it.
func exitStatus(err error) int {
	var exit *exec.ExitError
	if !errors.As(err, &exit) {
		if err != nil {
			return StatusLost
		}
		return 0
	}
	if status, ok := exit.Sys().(syscall.WaitStatus); ok && status.Signaled() {
		return 128 + int(status.Signal())
	}
	return exit.ExitCode()
}

// shell is bash, root's shell on the hosts Symphony makes, or sh where there is none.
func shell() string {
	if path, err := exec.LookPath("bash"); err == nil {
		return path
	}
	return "/bin/sh"
}

// homeAndEnvironment are the user's home and the agent's environment with HOME, which a service has
// none of.
func homeAndEnvironment() (string, []string) {
	home := os.Getenv("HOME")
	if home == "" {
		home = "/"
		if current, err := user.Current(); err == nil && current.HomeDir != "" {
			home = current.HomeDir
		}
	}
	return home, append(os.Environ(), "HOME="+home)
}
