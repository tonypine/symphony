package main

import (
	"os"
	"strings"
	"testing"
)

// The PowerShell that asks for administrator rights runs hidden, without prompts, and its output
// reaches the installer's console through a pipe.
func TestTheElevationRunsHiddenAndPipesItsOutput(t *testing.T) {
	command := elevationCommand(`C:\Users\Pat's\Downloads\symphony-agent-installer.exe`)
	line := strings.Join(command.Args, " ")
	if !strings.HasPrefix(line, "powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -Command ") ||
		!strings.Contains(line, `-FilePath 'C:\Users\Pat''s\Downloads\symphony-agent-installer.exe' -ArgumentList 'elevated' -Verb RunAs -Wait`) {
		t.Fatalf("args = %s", line)
	}
	if _, isFile := command.Stdout.(*os.File); isFile {
		t.Fatal("the output goes through a pipe")
	}
	if _, isFile := command.Stderr.(*os.File); isFile {
		t.Fatal("the errors go through a pipe")
	}
}
