// Package service runs the agent until it is told to stop: as a Windows service under the service
// manager (service_windows.go, golang.org/x/sys/windows/svc), or as a process stopped by an
// interrupt or SIGTERM (systemd, launchd, a terminal).
package service

import (
	"context"
	"os"
	"os/signal"
	"syscall"
)

// Name is the agent's Windows service, as the installer makes it.
const Name = "symphony-agent"

// runProcess runs run until an interrupt or SIGTERM.
func runProcess(run func(context.Context) error) error {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	return run(ctx)
}
