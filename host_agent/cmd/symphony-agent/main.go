// symphony-agent runs on a machine Symphony hosts environments and runs on. Cloud-init installs it
// as a systemd service with the channel's address and an enrolment token in /etc/symphony-agent/;
// on a macOS host it is a launchd daemon, and runs no environments.
//
// `symphony-agent as-user <uid> <gid> -- <program> [arguments...]` is its own helper on macOS: it
// starts a sandbox's runner and the desktop jobs as their user (macuser.ExecAsUser).
package main

import (
	"context"
	"flag"
	"log"
	"os"
	"os/signal"
	"runtime"
	"syscall"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/agent"
	"github.com/tonypine/symphony/host_agent/internal/apply"
	"github.com/tonypine/symphony/host_agent/internal/capacity"
	"github.com/tonypine/symphony/host_agent/internal/desktop"
	"github.com/tonypine/symphony/host_agent/internal/egress"
	"github.com/tonypine/symphony/host_agent/internal/machine"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/docker"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/macuser"
)

// version is set at build time: -ldflags "-X main.version=...".
var version = "dev"

func main() {
	if len(os.Args) > 1 && os.Args[1] == "as-user" {
		err := macuser.ExecAsUser(os.Args[2:])
		os.Stderr.WriteString(err.Error() + "\n")
		os.Exit(126)
	}
	configDir := flag.String("config-dir", "/etc/symphony-agent", "where cloud-init wrote url and enrolment-token")
	stateDir := flag.String("state-dir", "/var/lib/symphony-agent", "where the agent keeps its identity and projects")
	interval := flag.Duration("interval", 30*time.Second, "time between passes")
	maxSlots := flag.Int("max-slots", 4, "the most tickets' sandboxes the host takes at once")
	printVersion := flag.Bool("version", false, "print the version and exit")
	flag.Parse()

	if *printVersion {
		os.Stdout.WriteString(version + "\n")
		return
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	logger := log.New(os.Stderr, "", 0)
	proxy := egress.New(logger)
	defer proxy.Close()
	a := &agent.Agent{
		ConfigDir:       *configDir,
		StateDir:        *stateDir,
		Interval:        *interval,
		Version:         version,
		Hostname:        os.Hostname,
		Docker:          apply.Docker,
		Machine:         machine.New(),
		Sandboxes:       sandboxes(proxy, logger),
		MaxSlots:        *maxSlots,
		HostKind:        capacity.HostKind(runtime.GOOS),
		EnvironmentsOff: runtime.GOOS == "darwin",
		Log:             logger,
	}
	if err := a.Run(ctx); err != nil {
		logger.Fatal(err)
	}
}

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
		driver := macuser.New(proxy, jobs, executable, logger)
		// Startup is a trigger: a home a desktop job had open when the agent stopped is closed now.
		ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
		defer cancel()
		driver.CloseHomes(ctx)
		return driver
	}
	return nil
}
