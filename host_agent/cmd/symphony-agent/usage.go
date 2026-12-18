package main

import (
	"log"

	dockersandbox "github.com/tonypine/symphony/host_agent/internal/sandbox/docker"
	"github.com/tonypine/symphony/host_agent/internal/usage"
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
