// symphony-agent runs on a machine Symphony hosts environments on. Cloud-init installs it as a
// systemd service with the channel's address and an enrolment token in /etc/symphony-agent/.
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
	"github.com/tonypine/symphony/host_agent/internal/egress"
	"github.com/tonypine/symphony/host_agent/internal/machine"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/docker"
)

// version is set at build time: -ldflags "-X main.version=...".
var version = "dev"

func main() {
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
		ConfigDir: *configDir,
		StateDir:  *stateDir,
		Interval:  *interval,
		Version:   version,
		Hostname:  os.Hostname,
		Docker:    apply.Docker,
		Machine:   machine.New(),
		Sandboxes: sandboxes(proxy),
		MaxSlots:  *maxSlots,
		Log:       logger,
	}
	if err := a.Run(ctx); err != nil {
		logger.Fatal(err)
	}
}

// sandboxes is the sandbox driver of the host's kind: Docker on Linux, none yet elsewhere.
func sandboxes(proxy *egress.Proxy) sandbox.Driver {
	if runtime.GOOS == "linux" {
		return docker.New(proxy)
	}
	return nil
}
