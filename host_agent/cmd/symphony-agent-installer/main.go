// symphony-agent-installer installs the Symphony agent on a Windows machine. A person downloads it
// from Symphony's /join page, which serves it with Symphony's address after the program, and opens
// it: Windows asks to run it as administrator (it is unsigned: More info › Run anyway, then Yes),
// it installs the agent (installer.Script), starts the tray icon as the person and opens the
// agent's setup page, where the person types the pairing code Symphony shows.
//
// `symphony-agent-installer elevated` is the step that runs as administrator. Nothing is installed
// on another platform.
package main

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/installer"
)

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run() error {
	if runtime.GOOS != "windows" {
		return errors.New("the installer runs on Windows only")
	}
	self, err := os.Executable()
	if err != nil {
		return err
	}
	address, err := installer.ReadAddress(self)
	if err != nil {
		return err
	}
	if len(os.Args) > 1 && os.Args[1] == "elevated" {
		return install(address)
	}
	// Run again as administrator, and wait for it.
	elevate := fmt.Sprintf("$p = Start-Process -FilePath '%s' -ArgumentList 'elevated' -Verb RunAs -Wait -PassThru; exit $p.ExitCode", singleQuoted(self))
	if err := powershell("-Command", elevate); err != nil {
		return fmt.Errorf("the installer did not finish: %w", err)
	}
	// As the person, not as administrator: the tray icon and the setup page.
	agent := filepath.Join(os.Getenv("ProgramFiles"), "Symphony", "symphony-agent.exe")
	_ = exec.Command(agent, "tray").Start()
	return exec.Command("rundll32", "url.dll,FileProtocolHandler", installer.SetupURL).Run()
}

func install(address string) error {
	script, err := installer.Script(address)
	if err != nil {
		return err
	}
	return powershell("-ExecutionPolicy", "Bypass", "-EncodedCommand", installer.EncodedCommand(script))
}

func powershell(arguments ...string) error {
	command := exec.Command("powershell.exe", append([]string{"-NoProfile"}, arguments...)...)
	command.Stdin, command.Stdout, command.Stderr = os.Stdin, os.Stdout, os.Stderr
	return command.Run()
}

// singleQuoted is text inside a PowerShell single-quoted string: a quote is doubled.
func singleQuoted(text string) string { return strings.ReplaceAll(text, "'", "''") }
