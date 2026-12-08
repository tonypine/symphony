//go:build !windows

package console

import (
	"os/exec"
	"syscall"
)

// HideWindow changes nothing a program sees: only Windows opens a window for a console program. It
// leaves command with an empty SysProcAttr, so a test on any platform sees it went through here
// (Hidden).
func HideWindow(command *exec.Cmd) {
	if command.SysProcAttr == nil {
		command.SysProcAttr = &syscall.SysProcAttr{}
	}
}

// Hidden is whether command went through HideWindow.
func Hidden(command *exec.Cmd) bool {
	return command.SysProcAttr != nil
}
