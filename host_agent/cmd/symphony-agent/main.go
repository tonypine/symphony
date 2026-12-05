// symphony-agent runs on a machine Symphony hosts environments on. Cloud-init installs it as a
// systemd service with the channel's address and an enrolment token in /etc/symphony-agent/.
package main

import (
	"context"
	"flag"
	"log"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/agent"
	"github.com/tonypine/symphony/host_agent/internal/apply"
	"github.com/tonypine/symphony/host_agent/internal/machine"
)

// version is set at build time: -ldflags "-X main.version=...".
var version = "dev"

func main() {
	configDir := flag.String("config-dir", "/etc/symphony-agent", "where cloud-init wrote url and enrolment-token")
	stateDir := flag.String("state-dir", "/var/lib/symphony-agent", "where the agent keeps its identity and projects")
	interval := flag.Duration("interval", 30*time.Second, "time between passes")
	printVersion := flag.Bool("version", false, "print the version and exit")
	flag.Parse()

	if *printVersion {
		os.Stdout.WriteString(version + "\n")
		return
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	logger := log.New(os.Stderr, "", 0)
	a := &agent.Agent{
		ConfigDir: *configDir,
		StateDir:  *stateDir,
		Interval:  *interval,
		Version:   version,
		Hostname:  os.Hostname,
		Docker:    apply.Docker,
		Machine:   machine.New(),
		Log:       logger,
	}
	if err := a.Run(ctx); err != nil {
		logger.Fatal(err)
	}
}
