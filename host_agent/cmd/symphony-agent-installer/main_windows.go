package main

import (
	"context"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/console"
	"github.com/tonypine/symphony/host_agent/internal/installer"
	"github.com/tonypine/symphony/host_agent/internal/installui"
	"github.com/tonypine/symphony/host_agent/internal/installui/gui"
	"github.com/tonypine/symphony/host_agent/internal/trust"
)

func main() {
	self, err := os.Executable()
	if err != nil {
		gui.Alert(err.Error())
		os.Exit(1)
	}
	invocation := installui.ParseArgs(os.Args[1:])
	switch invocation.Mode {
	case installui.ModeElevatedInstall, installui.ModeElevatedUninstall:
		os.Exit(elevated(self, invocation))
	case installui.ModeUninstall:
		// The window runs from a copy, so the agent's folder, which holds this program, can go.
		if copy, err := copyToTemp(self); err == nil && exec.Command(copy, installui.ArgUninstallCopy).Start() == nil {
			return
		}
		gui.RunUninstall(&installui.UninstallFlow{Uninstall: installui.ElevatedUninstaller(self), Agent: installui.NewAgentPage().Snapshot})
	case installui.ModeUninstallWindow:
		gui.RunUninstall(&installui.UninstallFlow{Uninstall: installui.ElevatedUninstaller(self), Agent: installui.NewAgentPage().Snapshot})
	default:
		address, err := installer.ReadAddress(self)
		if err != nil {
			gui.Alert(err.Error())
			os.Exit(1)
		}
		ca, err := installer.ReadCA(self)
		if err != nil {
			gui.Alert(err.Error())
			os.Exit(1)
		}
		// The installer's own calls to Symphony trust the CA it carries, as the agent will.
		served, err := trust.FromPEM(ca)
		if err != nil {
			gui.Alert(err.Error())
			os.Exit(1)
		}
		client := &http.Client{}
		served.Apply(client)
		gui.RunInstall(address, &installui.Flow{
			Agent:          installui.NewAgentPage(),
			Install:        installui.ElevatedInstaller(self),
			AgentInstalled: installui.AgentInstalled,
			ServedDigest:   installui.ServedDigest(client, address),
			AfterInstall:   startTray,
			Every:          time.Second,
		})
	}
}

// elevated is a step run as administrator: its exit code.
func elevated(self string, invocation installui.Invocation) int {
	events, err := installui.OpenEventFile(invocation.Events)
	if err != nil {
		return 1
	}
	defer events.Close()
	ctx := context.Background()
	if invocation.Mode == installui.ModeElevatedUninstall {
		err = installui.UninstallAsAdministrator(ctx, self, invocation.WithVM, events)
	} else {
		var address string
		if address, err = installer.ReadAddress(self); err != nil {
			events.Emit(installui.Event{Kind: installui.EventFailed, Text: err.Error()})
		} else {
			err = installui.InstallAsAdministrator(ctx, self, address, events)
		}
	}
	if err != nil {
		return 1
	}
	return 0
}

// startTray starts the agent's tray icon as the person (the install runs as administrator).
func startTray() {
	paths, err := installui.DefaultPaths()
	if err != nil {
		return
	}
	command := exec.Command(filepath.Join(paths.Program, installui.AgentProgram), "tray")
	console.HideWindow(command)
	_ = command.Start()
}

// copyToTemp is a copy of the program at self in the temporary folder.
func copyToTemp(self string) (string, error) {
	data, err := os.ReadFile(self)
	if err != nil {
		return "", err
	}
	file, err := os.CreateTemp("", "symphony-agent-uninstall-*.exe")
	if err != nil {
		return "", err
	}
	defer file.Close()
	if _, err := file.Write(data); err != nil {
		return "", err
	}
	return file.Name(), nil
}
