//go:build !windows

package console

import (
	"os/exec"
	"reflect"
	"syscall"
	"testing"
)

func TestHideWindowChangesNothingOutsideWindows(t *testing.T) {
	command := exec.Command("true")
	if Hidden(command) {
		t.Fatal("a command is not hidden before HideWindow")
	}
	HideWindow(command)
	if !Hidden(command) || !reflect.DeepEqual(*command.SysProcAttr, syscall.SysProcAttr{}) {
		t.Fatalf("SysProcAttr = %+v", command.SysProcAttr)
	}
	if err := command.Run(); err != nil {
		t.Fatalf("the command runs as before: %v", err)
	}

	// What was set is kept.
	command = exec.Command("true")
	command.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	HideWindow(command)
	if !command.SysProcAttr.Setpgid {
		t.Fatalf("SysProcAttr = %+v", command.SysProcAttr)
	}
}
