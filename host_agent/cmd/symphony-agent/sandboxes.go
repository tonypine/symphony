//go:build !windows

package main

import (
	"context"
	"log"
	"os"
	"runtime"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/desktop"
	"github.com/tonypine/symphony/host_agent/internal/egress"
	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/docker"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/macuser"
)

func execAsUser(args []string) error { return macuser.ExecAsUser(args) }

// sandboxes is the sandbox driver of the host's kind, with the runner cache it starts runners from:
// Docker on Linux, a user per sandbox on macOS, none elsewhere.
func sandboxes(proxy *egress.Proxy, logger *log.Logger) (sandbox.Driver, *runnerrelease.Cache) {
	switch runtime.GOOS {
	case "linux":
		driver := docker.New(proxy)
		driver.Log = logger
		return driver, &runnerrelease.Cache{Root: driver.RunnerRoot}
	case "darwin":
		executable, err := os.Executable()
		if err != nil {
			logger.Printf("no sandboxes: the agent's own path: %v", err)
			return nil, nil
		}
		jobs := &desktop.Jobs{Lock: &desktop.Lock{Path: desktop.DefaultLockPath, Holder: "symphony-agent"}}
		// /var/run is emptied at boot: the lock file is made at start, so a QA pass, not root, finds it.
		if err := jobs.Lock.Ensure(); err != nil {
			logger.Printf("the desktop lock file: %v", err)
		}
		driver := macuser.New(proxy, jobs, executable, logger)
		// Startup is a trigger: a home a desktop job had open when the agent stopped is closed now,
		// and an Android mark no session holds (none lives yet) is cleared before the first report.
		ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
		defer cancel()
		driver.CloseHomes(ctx)
		driver.SweepAndroidMarks(ctx)
		return driver, &runnerrelease.Cache{Root: driver.RunnerRoot}
	}
	return nil, nil
}
