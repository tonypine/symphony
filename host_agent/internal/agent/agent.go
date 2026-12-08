// Package agent is the host agent's life: enrol once with the token cloud-init left, then every
// interval fetch the manifest, converge the machine on it and report, with the host's capacity for
// runs; beside that loop, hold the host's command stream open and carry out each command on the
// host's sandboxes (Runs).
package agent

import (
	"context"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/apply"
	"github.com/tonypine/symphony/host_agent/internal/capacity"
	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/machine"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/state"
	"github.com/tonypine/symphony/host_agent/internal/status"
)

// Agent is one machine's agent.
type Agent struct {
	// ConfigDir holds what cloud-init (or the Windows installer) wrote: `url` and, until enrolment,
	// `enrolment-token`; a machine without a token pairs with a code instead (Pair).
	ConfigDir string
	// StateDir holds the agent's identity and, under projects/, the Compose projects.
	StateDir string
	Interval time.Duration
	Version  string
	Hostname func() (string, error)
	Docker   apply.Runner
	Machine  interface{ Read() machine.Figures }
	// Sandboxes is the sandbox driver of the host's kind; nil refuses every command of the
	// stream (Symphony keeps what is refused, and sends it again at the agent's next start).
	Sandboxes sandbox.Driver
	// MaxSlots is the most tickets the host takes at once (capacity.Slots).
	MaxSlots int
	// HostKind is the kind of runs the host takes (capacity.HostKind), reported with its slots.
	HostKind string
	// EnvironmentsOff: the host runs no environments (macOS hosts): a manifest is not applied, and
	// one that holds an environment is reported failed.
	EnvironmentsOff bool
	Log             *log.Logger
	// Kind is what the agent enrols as: "machine" for a machine's agent, which owns the host VM
	// (VM) and takes no run itself; empty for a host's.
	Kind string
	// VM is the host VM a machine's agent owns; set, the agent runs as a machine (RunMachine).
	VM VM
	// Board is what the machine's status page and tray show; only a machine's agent keeps one.
	Board *status.Board
	// StartedAt is when the agent started, sent with every report: Symphony ends a host's recovery
	// on a report from an agent started after it.
	StartedAt time.Time

	client        *channel.Client
	commandStream *commands.Stream
	runs          *Runs
	applier       apply.Applier
	lastManifest  string
	machine       machineState
}

// Run enrols when the agent has no identity yet, then holds the command stream open and passes
// every Interval until ctx ends.
func (a *Agent) Run(ctx context.Context) error {
	if a.VM != nil {
		return a.RunMachine(ctx)
	}
	if err := a.Start(ctx); err != nil {
		return err
	}
	a.runs.Restore(ctx)
	var stream sync.WaitGroup
	stream.Add(1)
	go func() {
		defer stream.Done()
		_ = a.commandStream.Run(ctx, func(command commands.Command) error { return a.runs.Handle(ctx, command) })
	}()
	defer stream.Wait()
	for {
		a.Pass(ctx)
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(a.Interval):
		}
	}
}

// Start makes the channel's client: with the stored identity, or by enrolling, retried every
// Interval until Symphony answers; a refused token ends it.
func (a *Agent) Start(ctx context.Context) error {
	url, err := readText(filepath.Join(a.ConfigDir, "url"))
	if err != nil {
		return err
	}
	enrolled, ok, err := state.Load(a.StateDir)
	if err != nil {
		return err
	}
	for !ok {
		enrolled, err = a.enrol(ctx, url)
		if err == nil {
			break
		}
		if errors.Is(err, channel.ErrUnauthorized) || errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("enrolment: %w", err)
		}
		a.Log.Printf("enrolment: %v; again in %s", err, a.Interval)
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(a.Interval):
		}
	}
	if a.StartedAt.IsZero() {
		a.StartedAt = time.Now()
	}
	// The machine's setup page reads the client beside the agent (ChangeVMSettings).
	a.machine.mu.Lock()
	a.client = channel.New(url, enrolled.Credential)
	a.machine.mu.Unlock()
	a.commandStream = commands.New(url, enrolled.Credential, a.Log)
	a.runs = &Runs{Sandboxes: a.Sandboxes, Secret: a.client.RunSecret, Dir: filepath.Join(a.StateDir, "runs"), Log: a.Log}
	a.applier = apply.Applier{Root: filepath.Join(a.StateDir, "projects"), Run: a.Docker, Secret: a.client.Secret}
	a.Log.Printf("host %s, channel %s", enrolled.HostID, url)
	return nil
}

func (a *Agent) enrol(ctx context.Context, url string) (state.Enrolled, error) {
	tokenPath := filepath.Join(a.ConfigDir, "enrolment-token")
	token, err := readText(tokenPath)
	if err != nil {
		return state.Enrolled{}, err
	}
	name, err := a.Hostname()
	if err != nil {
		return state.Enrolled{}, err
	}
	enrolment, err := channel.New(url, "").Enrol(ctx, token, name, a.Version, a.Kind)
	if err != nil {
		return state.Enrolled{}, err
	}
	enrolled := state.Enrolled{HostID: enrolment.HostID, Credential: enrolment.Credential}
	if err := state.Save(a.StateDir, enrolled); err != nil {
		return state.Enrolled{}, err
	}
	// The token is spent: nothing should read it again.
	_ = os.Remove(tokenPath)
	a.Log.Printf("enrolled as %s", name)
	return enrolled, nil
}

// Pass fetches the manifest, converges on it and reports. A new manifest is reported applying
// first, and its secrets are read again. With EnvironmentsOff nothing is applied.
func (a *Agent) Pass(ctx context.Context) {
	m, err := a.client.Manifest(ctx)
	if err != nil {
		a.Log.Printf("manifest: %v", err)
		return
	}
	if a.EnvironmentsOff {
		a.reportWithoutEnvironments(ctx, m)
		return
	}
	changed := m.ID != a.lastManifest
	if changed {
		a.report(ctx, manifest.Report{Status: manifest.StatusApplying, HostManifestID: m.ID, Services: map[string]string{}})
	}
	report := manifest.Report{HostManifestID: m.ID}
	if err := a.applier.Apply(ctx, m, changed); err != nil {
		report.Status, report.Error = manifest.StatusFailed, err.Error()
		report.Services = map[string]string{}
		a.report(ctx, report)
		return
	}
	a.lastManifest = m.ID
	services := map[string][]string{}
	for _, project := range m.Projects {
		services[project.Name] = project.Services
	}
	report.Services, err = a.applier.Health(ctx, services)
	if err != nil {
		report.Status, report.Error = manifest.StatusFailed, err.Error()
		report.Services = map[string]string{}
	} else {
		report.Status, report.Error = Status(report.Services)
	}
	a.report(ctx, report)
}

// reportWithoutEnvironments reports a pass of a host that runs no environments: live, or failed
// naming the environments it was given.
func (a *Agent) reportWithoutEnvironments(ctx context.Context, m manifest.Manifest) {
	report := manifest.Report{Status: manifest.StatusLive, HostManifestID: m.ID, Services: map[string]string{}}
	if len(m.Projects) > 0 {
		names := make([]string, 0, len(m.Projects))
		for _, project := range m.Projects {
			names = append(names, project.Name)
		}
		sort.Strings(names)
		report.Status, report.Error = manifest.StatusFailed, "environments are off on this host ("+strings.Join(names, ", ")+")"
	}
	a.report(ctx, report)
}

// Status is a pass's status from its services' states: failed, naming the services down, when
// any is; applying while any is starting; else live.
func Status(services map[string]string) (status, cause string) {
	var down []string
	starting := false
	for service, health := range services {
		switch health {
		case apply.Stopped, apply.Unhealthy, apply.Missing:
			down = append(down, service+" is "+health)
		case apply.Starting:
			starting = true
		}
	}
	if len(down) > 0 {
		sort.Strings(down)
		return manifest.StatusFailed, strings.Join(down, ", ")
	}
	if starting {
		return manifest.StatusApplying, ""
	}
	return manifest.StatusLive, ""
}

// capabilityOffering is a sandbox driver whose sandboxes offer a run more than their kind.
type capabilityOffering interface {
	Capabilities() map[string]string
}

func (a *Agent) report(ctx context.Context, report manifest.Report) {
	figures := a.Machine.Read()
	report.Machine = manifest.Machine(figures)
	// A host without a sandbox driver takes no run.
	report.Capacity = &manifest.Capacity{HostKind: a.HostKind}
	if a.Sandboxes != nil {
		report.Capacity.SlotsTotal = capacity.Slots(a.MaxSlots, figures.VCPU, figures.RAMGB)
		report.Capacity.SlotsUsed = a.runs.SlotsUsed()
		report.Runs = a.runs.Reported(ctx, time.Now())
		if offering, ok := a.Sandboxes.(capabilityOffering); ok {
			report.Capacity.Capabilities = offering.Capabilities()
		}
	}
	report.AgentVersion = a.Version
	report.AgentStartedAt = a.StartedAt.UTC().Format(time.RFC3339)
	if _, err := a.client.Report(ctx, report); err != nil {
		a.Log.Printf("report: %v", err)
	}
}

func readText(path string) (string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	text := strings.TrimSpace(string(data))
	if text == "" {
		return "", fmt.Errorf("%s is empty", path)
	}
	return text, nil
}
