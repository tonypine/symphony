//go:build !windows

package console

import (
	"os/exec"
	"testing"
)

func TestHideWindowChangesNothingOutsideWindows(t *testing.T) {
	command := exec.Command("true")
	HideWindow(command)
	if command.SysProcAttr != nil {
		t.Fatalf("SysProcAttr = %+v", command.SysProcAttr)
	}
}
