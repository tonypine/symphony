//go:build !unix

package hostcommand

import (
	"os"
	"os/exec"
)

// Supported says whether this host takes commands: not a Windows machine.
const Supported = false

func inItsOwnGroup(*exec.Cmd) {}

func signalGroup(command *exec.Cmd, _ bool) { _ = command.Process.Kill() }

func endedBySignal(error) bool { return false }

func exitStatus(error) int { return StatusLost }

// Bound runs no command here.
func Bound([]string) int { return StatusNotStarted }

func readWaiting(*os.File, string, *outbox, []byte) {}

func shell() string { return "" }

func homeAndEnvironment() (string, []string) { return "", nil }
