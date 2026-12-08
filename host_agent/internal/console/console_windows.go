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
