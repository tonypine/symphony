//go:build !unix

package hostcommand

import "os/exec"

// Supported says whether this host takes commands: not a Windows machine.
const Supported = false

func inItsOwnGroup(*exec.Cmd) {}

func signalGroup(command *exec.Cmd, _ bool) { _ = command.Process.Kill() }

func exitStatus(error) int { return StatusLost }

func shell() string { return "" }

func homeAndEnvironment() (string, []string) { return "", nil }
