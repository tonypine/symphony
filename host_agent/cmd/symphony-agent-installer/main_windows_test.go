package main

import (
	"testing"

	"golang.org/x/sys/windows"
)

// The PowerShell that asks for administrator rights opens no window.
func TestTheElevationOpensNoPowerShellWindow(t *testing.T) {
	command := elevationCommand(`C:\Users\pat\Downloads\symphony-agent-installer.exe`)
	if command.SysProcAttr == nil || !command.SysProcAttr.HideWindow || command.SysProcAttr.CreationFlags&windows.CREATE_NO_WINDOW == 0 {
		t.Fatalf("SysProcAttr = %+v", command.SysProcAttr)
	}
}
