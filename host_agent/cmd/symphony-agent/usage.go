package main

import (
	"context"
	"io"
	"log"

	dockersandbox "github.com/tonypine/symphony/host_agent/internal/sandbox/docker"
	"github.com/tonypine/symphony/host_agent/internal/usage"
	"github.com/tonypine/symphony/host_agent/internal/vmusage"
)

// usageMeter reads what the environments' services use on a host of the operating system goos; nil on one that is not
// Linux, whose Docker daemon is in a VM of its own, and on one with no local daemon.
func usageMeter(goos string, logger *log.Logger) *usage.Meter {
	if goos != "linux" {
		return nil
	}
	socket, err := dockersandbox.DaemonSocket()
	if err != nil {
		logger.Printf("usage: %v; what the environments use is not read", err)
		return nil
	}
	return usage.New(socket, logger)
}

// printFromVM is vmusage's command, run as root in a VM by the Mac's agent: what the VM uses until out is closed, or its
// diagnostics.
func printFromVM(command string, out, failures io.Writer) error {
	if command == vmusage.DiagnosticsCommand {
		return vmusage.PrintDiagnostics(out)
	}
	return vmusage.Print(context.Background(), out, log.New(failures, "", 0))
}
