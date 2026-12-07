//go:build !windows

package main

import (
	"log"
	"os"
	"runtime"

	"github.com/tonypine/symphony/host_agent/internal/desktop"
	"github.com/tonypine/symphony/host_agent/internal/egress"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/docker"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/macuser"
)

func execAsUser(args []string) error { return macuser.ExecAsUser(args) }

// sandboxes is the sandbox driver of the host's kind: Docker on Linux, a user per sandbox on macOS,
// none elsewhere.
func sandboxes(proxy *egress.Proxy, logger *log.Logger) sandbox.Driver {
	switch runtime.GOOS {
	case "linux":
		return docker.New(proxy)
	case "darwin":
		executable, err := os.Executable()
		if err != nil {
			logger.Printf("no sandboxes: the agent's own path: %v", err)
			return nil
		}
		jobs := &desktop.Jobs{Lock: &desktop.Lock{Path: desktop.DefaultLockPath, Holder: "symphony-agent"}}
		// /var/run is emptied at boot: the lock file is made at start, so a QA pass, not root, finds it.
		if err := jobs.Lock.Ensure(); err != nil {
			logger.Printf("the desktop lock file: %v", err)
		}
		return macuser.New(proxy, jobs, executable, logger)
	}
	return nil
}
