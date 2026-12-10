package console

import (
	"os/exec"
	"syscall"

	"golang.org/x/sys/windows"
)

// HideWindow has command start with no console window (CREATE_NO_WINDOW) and its window, if it
// opens one, hidden. Its output still reaches command's Stdout and Stderr.
func HideWindow(command *exec.Cmd) {
	if command.SysProcAttr == nil {
		command.SysProcAttr = &syscall.SysProcAttr{}
	}
	command.SysProcAttr.HideWindow = true
	command.SysProcAttr.CreationFlags |= windows.CREATE_NO_WINDOW
}

// Hidden is whether command went through HideWindow: it starts with no console window.
func Hidden(command *exec.Cmd) bool {
	return command.SysProcAttr != nil && command.SysProcAttr.HideWindow && command.SysProcAttr.CreationFlags&windows.CREATE_NO_WINDOW != 0
}
