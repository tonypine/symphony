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
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/console"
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
	if err := elevationCommand(self).Run(); err != nil {
		return fmt.Errorf("the installer did not finish: %w", err)
	}
	// As the person, not as administrator: the tray icon and the setup page.
	agent := filepath.Join(os.Getenv("ProgramFiles"), "Symphony", "symphony-agent.exe")
	_ = exec.Command(agent, "tray").Start()
	return exec.Command("rundll32", "url.dll,FileProtocolHandler", installer.SetupURL).Run()
}

// elevationCommand runs the installer at self again as administrator and waits for it: the
// PowerShell that asks for it opens no window, and what it writes goes to the installer's own
// console through a pipe.
func elevationCommand(self string) *exec.Cmd {
	elevate := fmt.Sprintf("$p = Start-Process -FilePath '%s' -ArgumentList 'elevated' -Verb RunAs -Wait -PassThru; exit $p.ExitCode", singleQuoted(self))
	command := exec.Command("powershell.exe", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", elevate)
	// A writer that is not a file has exec copy the output through a pipe: a program with no
	// console of its own could not write to the installer's.
	command.Stdout, command.Stderr = struct{ io.Writer }{os.Stdout}, struct{ io.Writer }{os.Stderr}
	console.HideWindow(command)
	return command
}

// install runs the install script in the elevated installer's own console, the window that shows
// the install's steps and, when one fails, waits for Enter: the one window the install opens, so
// its PowerShell shares it rather than opening another.
func install(address string) error {
	script, err := installer.Script(address)
	if err != nil {
		return err
	}
	command := exec.Command("powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-EncodedCommand", installer.EncodedCommand(script))
	command.Stdin, command.Stdout, command.Stderr = os.Stdin, os.Stdout, os.Stderr
	return command.Run()
}

// singleQuoted is text inside a PowerShell single-quoted string: a quote is doubled.
func singleQuoted(text string) string { return strings.ReplaceAll(text, "'", "''") }
