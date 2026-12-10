package console

import (
	"os/exec"
	"syscall"
	"testing"

	"golang.org/x/sys/windows"
)

func TestHideWindowStartsTheProgramWithNoWindow(t *testing.T) {
	command := exec.Command("powershell.exe")
	if Hidden(command) {
		t.Fatal("a command is not hidden before HideWindow")
	}
	HideWindow(command)
	if !Hidden(command) || command.SysProcAttr == nil || !command.SysProcAttr.HideWindow || command.SysProcAttr.CreationFlags&windows.CREATE_NO_WINDOW == 0 {
		t.Fatalf("SysProcAttr = %+v", command.SysProcAttr)
	}

	// Flags already set are kept.
	command = exec.Command("powershell.exe")
	command.SysProcAttr = &syscall.SysProcAttr{CreationFlags: windows.CREATE_NEW_PROCESS_GROUP}
	HideWindow(command)
	if command.SysProcAttr.CreationFlags != windows.CREATE_NEW_PROCESS_GROUP|windows.CREATE_NO_WINDOW {
		t.Fatalf("flags = %#x", command.SysProcAttr.CreationFlags)
	}
}
