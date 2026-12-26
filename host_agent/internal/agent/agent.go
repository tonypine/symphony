// Package agent is the host agent's life: enrol once with the token cloud-init left, then every
// interval fetch the manifest, converge the machine on it and report, with the host's capacity for
// runs; beside that loop, report the host whenever the pass has not for an interval (Heartbeat),
// and hold the host's command stream open and carry out each command on the host's sandboxes
// (Runs), or, for agent.update, on the agent's own program (Update).
package agent

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/apply"
	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/githubrunner"
	"github.com/tonypine/symphony/host_agent/internal/hostcommand"
	"github.com/tonypine/symphony/host_agent/internal/machine"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/reconnect"
	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/selfupdate"
	"github.com/tonypine/symphony/host_agent/internal/state"
	"github.com/tonypine/symphony/host_agent/internal/status"
	"github.com/tonypine/symphony/host_agent/internal/trust"
	"github.com/tonypine/symphony/host_agent/internal/usage"
	"github.com/tonypine/symphony/host_agent/internal/vmcheck"
	"github.com/tonypine/symphony/host_agent/internal/vmsession"
	"github.com/tonypine/symphony/host_agent/internal/vmusage"
)

// Agent is one machine's agent.
type Agent struct {
	// ConfigDir holds what cloud-init (or the Windows installer) wrote: `url` and, until enrolment,
	// `enrolment-token`; a machine without a token pairs with a code instead (Pair).
	ConfigDir string
	// StateDir holds the agent's identity and, under projects/, the Compose projects.
	StateDir string
	Interval time.Duration
	// AnswerTimeout is how long a pass or a report waits for one answer of the hypervisor or Docker (answerTimeout when zero).
	AnswerTimeout time.Duration
	Version       string
	Hostname      func() (string, error)
	Docker        apply.Runner
	// FindDocker is the path of the host's docker CLI, empty when it has none and so no container and no
	// volume, and an error when it has one the agent may not run; nil on a host that has one for its
	// sandboxes (Docker).
	FindDocker func() (string, error)
	Machine    interface{ Read() machine.Figures }
	// PullDigest pulls a deploy's image; through the host's Docker daemon (docker.Driver.PullDigest) when nil.
	PullDigest func(ctx context.Context, image string, credential sandbox.RegistryCredential) error
	// Sandboxes is the sandbox driver of the host's kind; nil refuses every command of the
	// stream (Symphony keeps what is refused, and sends it again at the agent's next start).
	Sandboxes sandbox.Driver
	// Runners is the runner cache the driver starts runners from, filled from Symphony, and the
	// Claude Code versions its runs use, filled from Anthropic with DownloadClaudeCode
	// (runnerrelease.ClaudeCodeDownload from Anthropic's releases when nil).
	Runners            *runnerrelease.Cache
	DownloadClaudeCode runnerrelease.Download
	// GitHubJobs is where the host runs GitHub jobs, a Mac's machine in its job VMs (package jobvm); nil for one that runs
	// none.
	GitHubJobs githubrunner.Machine
	// VMChecks are what a new host VM passes before it takes work; nil for none.
	VMChecks *vmcheck.Checks
	// MaxSlots is the most tickets the host takes at once (capacity.Slots) until Symphony sends its limits (Runs.SetLimits).
	MaxSlots int
	// HostKind is the kind of runs the host takes (capacity.HostKind), reported with its slots.
	HostKind string
	// EnvironmentsOff: the host runs no environments (macOS hosts): a manifest is not applied, and
	// one that holds an environment is reported failed.
	EnvironmentsOff bool
	// Usage reads what the services of the host's environments use; nil on a host that is not Linux.
	Usage *usage.Meter
	// VMUsage keeps what this host or machine, and each VM a Mac made, uses by minute until a report took it; nil keeps none.
	VMUsage *vmusage.Recorder
	// containerOwners are the containers of the last reading of what the host uses, and containersUnread why they could not be
	// listed, as it was logged: the reading's alone (workItemsOf).
	containerOwners  map[string]containerOwner
	containersUnread string
	Log              *log.Logger
	// Kind is what the agent enrols as: "machine" for a machine's agent, which owns the host VM
	// (VM) and takes no run itself; empty for a host's.
	Kind string
	// VM is the first host VM a machine's agent owns; set, the agent runs as a machine (RunMachine). Fleet is the VMs
	// beside it; nil for a machine that keeps none.
	VM    VM
	Fleet Fleet
	// Trust is what the agent's calls to Symphony trust (trust.Load of ConfigDir when nil): the
	// system's roots, and Symphony's own CA when the config folder holds one.
	Trust *trust.Trust
	// Board is what the machine's status page and tray show; only a machine's agent keeps one.
	Board *status.Board
	// StartedAt is when the agent started, sent with every report: Symphony ends a host's recovery
	// on a report from an agent started after it.
	StartedAt time.Time
	// Executable is the agent's own program and Digest its SHA-256, read at start (an update swaps
	// the file later): Digest goes with every report, and agent.update swaps Executable (Update).
	// OnTrial says this start runs a new build that has not reported yet (selfupdate.Settle): a
	// report Symphony takes and a command stream that heard from Symphony end the trial
	// (commitUpdate); one that has not ended within TrialTimeout (selfupdate.TrialTimeout when zero)
	// exits, and its supervisor's next starts roll it back. Exit ends the process for the supervisor
	// to start the new build (os.Exit when nil).
	Executable   string
	Digest       string
	OnTrial      bool
	TrialTimeout time.Duration
	Exit         func(code int)
	// SetupProgram is the installer's copy on a Windows machine, kept on Symphony's build
	// (keepSetupProgram); empty elsewhere.
	SetupProgram string

	client *channel.Client
	// requestTimeout is how long Symphony has to answer a request (channel.New's when zero).
	requestTimeout time.Duration
	// hostID is the agent's own host, from its identity: a machine's, which its host VM is made for.
	hostID        string
	commandStream *commands.Stream
	runs          *Runs
	githubRunners *githubrunner.Runners
	// hostCommands runs the commands a person gives the host (symphony host ssh).
	hostCommands hostcommand.Runner
	// vmSessions runs a person's live sessions on the VM: its shell, and a Mac's desktop (session.open).
	vmSessions vmsession.Sessions
	// readings are the answers Symphony asked for that are still being read (read).
	readings sync.WaitGroup
	// dataCopier carries a site's data to or from another host. converging is held by a pass that brings the host to its
	// manifest and by the copy while a service of the data is stopped.
	dataCopier   apply.DataCopier
	converging   sync.Mutex
	applier      apply.Applier
	lastManifest string
	machine      machineState
	heartbeat    heartbeat
	// deployer carries the host's deploys out, and adopted is what the last pass made of the projects
	// Symphony took over (environments.go).
	deployer *apply.Deployer
	adopted  adopted
	// leaving is what goes from the host (removals.go).
	leaving leaving
	// passNow asks for a pass at once (askPass).
	passNow chan struct{}
	// reservedMemoryMB is what the manifest keeps of the host's memory for its environments.
	reservedMemoryMB atomic.Int64
	// reportNow asks the heartbeat to report at once (askReport).
	reportNow chan struct{}
	// claudeCode fetches the Claude Code Symphony pins ahead of the host's runs.
	claudeCode *ClaudeCodeKeeper
	// updateInstalled: an agent.update put the new build in place; the agent exits once Symphony has
	// the ack. commitOnce ends a new build's trial once, when Symphony took a report
	// (reportWasTaken) and the command stream heard from Symphony (commandStreamWasHeard).
	updateInstalled       atomic.Bool
	commitOnce            sync.Once
	trialEnded            atomic.Bool
	reportWasTaken        atomic.Bool
	commandStreamWasHeard atomic.Bool
}

// heartbeat is what the host last said of its environments and when it last reported, so a pass
// that waits (on the manifest, on an image pull) does not leave the host silent: Symphony ends the
// runs of a silent host.
type heartbeat struct {
	// reporting is held from what a host's report says being read until Symphony has it: a pass and the heartbeat report
	// from loops of their own, and the older of two that crossed would stand as how the host is until the next.
	reporting sync.Mutex
	// sending is held only while a report is on its way: what ReportBeside waits for, whatever the holder of reporting reads.
	sending sync.Mutex
	mu      sync.Mutex
	// last is the latest report a pass sent, which Heartbeat repeats; known once a pass reported.
	last  manifest.Report
	known bool
	// read is what the latest report said that Docker, or the driver of the host's sandboxes, was asked for.
	read manifest.Report
	// applying is the manifest a pass is applying now, empty between applies.
	applying string
	// contents is what the last pass saw on the host beside its runs, and when, which every report says.
	contents   *manifest.HostContents
	contentsAt time.Time
	// dataBytes is how much the sites' data held when it was last measured (dataBytesAt).
	dataBytes   map[string]int64
	dataBytesAt time.Time
	sentAt      time.Time
	// missed are the reports Symphony has not taken since the last it took, which the next one tells it; nil for none.
	missed *manifest.MissedReports
}

// Run enrols when the agent has no identity yet, then holds the command stream open and passes
// every Interval, sooner while a service is starting, until ctx ends.
func (a *Agent) Run(ctx context.Context) error {
	if a.VM != nil {
		return a.RunMachine(ctx)
	}
	if err := a.Start(ctx); err != nil {
		return err
	}
	go a.watchTrial(ctx)
	var stream sync.WaitGroup
	stream.Add(1)
	go func() {
		defer stream.Done()
		_ = a.commandStream.Run(ctx, func(command commands.Command) error { return a.handleHostCommand(ctx, command) })
	}()
	// Once the stream stopped, the commands a person gave the host and its readings are ended with the agent.
	defer a.hostCommands.Wait()
	defer a.vmSessions.Wait()
	defer a.readings.Wait()
	defer stream.Wait()
	var beating sync.WaitGroup
	beating.Add(1)
	go func() {
		defer beating.Done()
		a.beat(ctx)
	}()
	beating.Add(1)
	go func() {
		defer beating.Done()
		a.beatBeside(ctx)
	}()
	defer beating.Wait()
	if a.githubRunners != nil {
		go a.githubRunners.WatchDisk(ctx, func() (float64, float64) { return machine.DiskGB(), machine.DiskFreeGB() })
		go a.githubRunners.WatchMemory(ctx, func() (int, int) { return machine.AvailableMB(), a.runs.FreeMemoryFloorMB() })
	}
	go a.runs.WatchMemory(ctx)
	if !a.EnvironmentsOff {
		var restoring sync.WaitGroup
		restoring.Add(1)
		go func() {
			defer restoring.Done()
			a.restoreVolumes(ctx)
		}()
		defer restoring.Wait()
	}
	defer a.readUsage(ctx)()
	defer a.recordVMUsage(ctx)()
	// The heartbeat reports the host while its sandboxes are set up again, which may wait on a
	// slow docker or a runtime's fill: a silent host's runs are ended. The run commands, which
	// the stream may hand over already, wait until it is over (Runs.restored).
	a.runs.Restore(ctx)
	if a.VMChecks != nil {
		var checking sync.WaitGroup
		checking.Add(1)
		go func() {
			defer checking.Done()
			a.VMChecks.Run(ctx, a.askReport)
		}()
		defer checking.Wait()
	}
	if a.keepsClaudeCode() {
		var keeping sync.WaitGroup
		keeping.Add(1)
		go func() {
			defer keeping.Done()
			a.claudeCode.Run(ctx)
		}()
		defer keeping.Wait()
	}
	settling := 0
	for {
		a.Pass(ctx)
		next := a.Interval
		if settling++; !a.startsServices() {
			settling = 0
		} else if settling <= settlePasses {
			next = min(settleInterval, a.Interval)
		}
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(next):
		case <-a.passNow:
		}
	}
}

// settleInterval is how soon a host with a service still starting is passed over again, for settlePasses in a row: what
// waits for that service (a deploy, a move's maintenance page, the connector that replaces another) goes on once it is
// up, not at the next Interval. One that never comes up has the host passed over every Interval again.
const (
	settleInterval = 2 * time.Second
	settlePasses   = 30
)

// startsServices is whether the last pass read a service as starting.
func (a *Agent) startsServices() bool {
	a.heartbeat.mu.Lock()
	defer a.heartbeat.mu.Unlock()
	for _, health := range a.heartbeat.last.Services {
		if health == apply.Starting {
			return true
		}
	}
	return false
}

// Start makes the channel's client: with the stored identity, or by enrolling, retried every
// Interval until Symphony answers; a refused token ends it.
func (a *Agent) Start(ctx context.Context) error {
	url, err := readText(filepath.Join(a.ConfigDir, "url"))
	if err != nil {
		return err
	}
	if err := a.loadTrust(); err != nil {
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
	a.client = a.channel(url, enrolled.Credential)
	a.hostID = enrolled.HostID
	a.machine.mu.Unlock()
	a.commandStream = commands.New(url, enrolled.Credential, a.Log)
	// Its own connections, as the channel's client has: neither waits on, nor keeps up, one the other is stuck on.
	a.commandStream.HTTP.Transport = reconnect.NewTransport(a.Trust.Transport())
	a.commandStream.AgentStartedAt = a.StartedAt.UTC().Format(time.RFC3339)
	a.commandStream.Answered = a.commandAnswered
	a.commandStream.Connected = a.commandStreamHeard
	downloadClaudeCode := a.DownloadClaudeCode
	if downloadClaudeCode == nil {
		downloadClaudeCode = runnerrelease.ClaudeCodeDownload("", &http.Client{}, 0)
	}
	a.reportNow, a.passNow = make(chan struct{}, 1), make(chan struct{}, 1)
	// A machine reports from its pass, which a wake runs at once; a host from its heartbeat.
	changed := a.askReport
	if a.VM != nil {
		changed = a.WakeUp
	}
	a.claudeCode = &ClaudeCodeKeeper{Cache: a.Runners, Download: downloadClaudeCode, Changed: changed, Log: a.Log}
	a.runs = &Runs{
		Sandboxes: a.Sandboxes, Runners: a.Runners, DownloadRunner: a.client.Runner, DownloadClaudeCode: downloadClaudeCode,
		PullCredential: a.client.ImagePullCredential, PullRefused: a.client.RefuseImagePullCredential, Secret: a.client.RunSecret, Dir: filepath.Join(a.StateDir, "runs"), Log: a.Log,
		PinnedClaudeCode: a.claudeCode.Folder, Changed: changed, restored: make(chan struct{}),
	}
	if a.GitHubJobs != nil {
		a.githubRunners = &githubrunner.Runners{Machine: a.GitHubJobs, Configure: a.client.GitHubRunnerConfiguration, MemoryMB: a.runs.PlaceMaxMB, DiskGB: a.runs.PlaceDiskGB, Changed: changed, Log: a.Log}
		if a.githubRunners.SharesMemory() {
			a.runs.GitHubJobs, a.githubRunners.ShareMemory = a.githubRunners, a.runs.ShareWithGitHubJob
		}
	}
	a.hostCommands.Symphony, a.hostCommands.Log = a.client, a.Log
	a.hostCommands.Scopes = hostcommand.SystemdScopes(filepath.Join(a.StateDir, "host-commands"))
	a.hostCommands.Scopes.EndLeftovers(ctx, a.Log)
	a.setUpVMSessions()
	a.applier = apply.Applier{Root: filepath.Join(a.StateDir, "projects"), Run: a.Docker, Secret: a.client.Secret, RunProgram: apply.RunHostProgram}
	a.deployer = a.newDeployer()
	a.dataCopier.Applier, a.dataCopier.Symphony, a.dataCopier.Stream, a.dataCopier.Log = a.applier, a.client, apply.DockerStream, a.Log
	a.dataCopier.Alone = func(do func() error) error {
		a.converging.Lock()
		defer a.converging.Unlock()
		return do()
	}
	a.Log.Printf("host %s, channel %s", enrolled.HostID, url)
	return nil
}

// loadTrust reads Symphony's CA from the config folder once (trust.Load), unless Trust is set.
func (a *Agent) loadTrust() error {
	if a.Trust != nil {
		return nil
	}
	loaded, err := trust.Load(a.ConfigDir)
	if err != nil {
		return err
	}
	a.Trust = loaded
	if loaded.HasCA() {
		a.Log.Printf("trusting Symphony's CA from %s", loaded.CAPath)
	}
	return nil
}

// channel is a client of the channel at url, trusting what Trust trusts.
func (a *Agent) channel(url, credential string) *channel.Client {
	client := channel.New(url, credential)
	if a.requestTimeout > 0 {
		client.HTTP.Timeout = a.requestTimeout
	}
	client.HTTP.Transport = reconnect.NewTransport(a.Trust.Transport())
	return client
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
	enrolment, err := a.channel(url, "").Enrol(ctx, token, name, a.Version, a.Kind)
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
// first, and its secrets are read again. How the services are is reported whatever came of it: one project
// that can't be brought up says nothing of the others, the connector first. With EnvironmentsOff nothing is
// applied.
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
	a.keepManifest(m)
	changed := m.ID != a.lastManifest
	if changed {
		a.report(ctx, a.applying(m.ID))
	}
	// Before the pass too, which may take long: what serves already is read meanwhile.
	a.watchUsage(m)
	report := manifest.Report{HostManifestID: m.ID}
	applied := a.apply(ctx, m, changed)
	if applied == nil {
		a.lastManifest = m.ID
	}
	a.watchUsage(m)
	report.ServicesReadAt = time.Now()
	services, unread := a.readHealth(ctx, m)
	a.markPaused(m, services)
	leaveOutUndos(m, services)
	report.Services = services
	if err := errors.Join(applied, unread); err != nil {
		report.Status, report.Error = manifest.StatusFailed, err.Error()
	} else {
		report.Status, report.Error = Status(services)
	}
	a.report(ctx, report)
}

// readHealth is how the services of m are, or why Docker did not say it.
func (a *Agent) readHealth(ctx context.Context, m manifest.Manifest) (map[string]string, error) {
	ctx, cancel := context.WithTimeout(ctx, a.answerWithin())
	defer cancel()
	services, err := a.applier.Health(ctx, a.services(m))
	if err != nil && errors.Is(ctx.Err(), context.DeadlineExceeded) {
		err = fmt.Errorf("no answer in %s for Docker's list of services: %w", a.answerWithin(), err)
	}
	return services, err
}

// applying reports the manifest being applied, with the services as a pass last read them, and when.
func (a *Agent) applying(manifestID string) manifest.Report {
	a.heartbeat.mu.Lock()
	defer a.heartbeat.mu.Unlock()
	return a.heartbeat.applyingReport(manifestID)
}

// applyingReport is applying's, for a caller that holds the lock.
func (h *heartbeat) applyingReport(manifestID string) manifest.Report {
	report := manifest.Report{Status: manifest.StatusApplying, HostManifestID: manifestID, Services: h.last.Services, ServicesReadAt: h.last.ServicesReadAt}
	if report.Services == nil {
		report.Services = map[string]string{}
	}
	return report
}

// apply converges the machine on m, marked applying meanwhile, so the heartbeat says what the
// host is doing for as long as the apply takes.
func (a *Agent) apply(ctx context.Context, m manifest.Manifest, changed bool) error {
	a.heartbeat.mu.Lock()
	a.heartbeat.applying = m.ID
	a.heartbeat.mu.Unlock()
	defer func() {
		a.heartbeat.mu.Lock()
		a.heartbeat.applying = ""
		a.heartbeat.mu.Unlock()
	}()
	return a.converge(ctx, m, changed)
}

// beat runs Heartbeat every Interval until ctx ends, and reports at once when asked (askReport).
func (a *Agent) beat(ctx context.Context) {
	for {
		select {
		case <-ctx.Done():
			return
		case <-time.After(a.Interval):
			a.Heartbeat(ctx, time.Now())
		case <-a.reportNow:
			a.Heartbeat(ctx, time.Now().Add(a.Interval))
		}
	}
}

// keepsClaudeCode says whether the agent keeps the pinned Claude Code (ClaudeCodeKeeper): a host
// with sandboxes and a runner cache to fetch it into. One without reports no Claude Code at all,
// never a fetch that does not happen.
func (a *Agent) keepsClaudeCode() bool { return a.Sandboxes != nil && a.Runners != nil }

// askReport asks the heartbeat to report now: what the host reports changed between passes. A
// request already waiting covers it.
func (a *Agent) askReport() {
	select {
	case a.reportNow <- struct{}{}:
	default:
	}
}

// Heartbeat reports the host when nothing was reported for an Interval at now, whatever the pass
// waits on: the manifest, or an apply pulling images with no bound. While an apply runs, the host
// is reported applying its manifest, its services as the last pass read them; else as the last pass left it, and
// applying before any pass reported. The report carries the host's runs and capacity as every report does.
func (a *Agent) Heartbeat(ctx context.Context, now time.Time) {
	a.heartbeat.reporting.Lock()
	defer a.heartbeat.reporting.Unlock()
	a.heartbeat.mu.Lock()
	if now.Sub(a.heartbeat.sentAt) < a.Interval {
		a.heartbeat.mu.Unlock()
		return
	}
	report := a.heartbeat.passReport()
	a.heartbeat.mu.Unlock()
	a.send(ctx, report)
}

// passReport is what the heartbeat says of the host's environments; its caller holds mu.
func (h *heartbeat) passReport() manifest.Report {
	switch {
	case h.applying != "":
		return h.applyingReport(h.applying)
	case !h.known:
		return manifest.Report{Status: manifest.StatusApplying, Services: map[string]string{}}
	}
	return h.last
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

// passEnding is a sandbox driver that ends the QA passes of a runner that is gone and says which are not
// closed.
type passEnding interface {
	UnclosedPasses() []manifest.UnclosedPass
	UnclosedPassesReported()
}

// desktopSharing is a sandbox driver whose host has one desktop, which its work has in turn.
type desktopSharing interface {
	DesktopTurns() *manifest.Desktop
}

// placeCounting is a sandbox driver that knows how many of its sandboxes may run at once, as a Mac's: what its VMs leave.
type placeCounting interface {
	Places(ctx context.Context) (int, error)
}

// operatorReachable is a sandbox driver whose host a person reaches over SSH.
type operatorReachable interface {
	OperatorAccess() manifest.OperatorAccess
}

// report sends a pass's report and keeps it as what the heartbeat repeats.
func (a *Agent) report(ctx context.Context, report manifest.Report) {
	readAt := time.Now()
	contents := a.contents(ctx)
	dataBytes := a.dataBytes(ctx)
	a.heartbeat.reporting.Lock()
	defer a.heartbeat.reporting.Unlock()
	a.heartbeat.mu.Lock()
	a.heartbeat.contents, a.heartbeat.contentsAt = contents, readAt
	if dataBytes != nil {
		a.heartbeat.dataBytes, a.heartbeat.dataBytesAt = dataBytes, readAt
	}
	a.heartbeat.last, a.heartbeat.known = report, true
	a.heartbeat.mu.Unlock()
	a.send(ctx, report)
}

// send reports the host: report with its figures, capacity and runs. Its caller holds heartbeat.reporting.
func (a *Agent) send(ctx context.Context, report manifest.Report) {
	a.putKnown(&report)
	a.putRead(ctx, &report)
	usageAccepted, vmUsageAccepted := a.putUsage(&report), a.putVMUsage(&report)
	answer, err := a.sendRead(ctx, report)
	if err != nil {
		return
	}
	if a.githubRunners != nil {
		_ = a.asking(ctx, a.dockers("removal of the ended GitHub runners"), func(ctx context.Context) error {
			a.githubRunners.Taken(ctx, report.GitHubRunners)
			return nil
		})
	}
	usageAccepted()
	vmUsageAccepted()
	a.runsReported(answer)
}

// sendRead delivers a report whose readings are done, and keeps what they answered for ReportBeside.
func (a *Agent) sendRead(ctx context.Context, report manifest.Report) (channel.ReportAnswer, error) {
	a.heartbeat.sending.Lock()
	defer a.heartbeat.sending.Unlock()
	a.heartbeat.mu.Lock()
	a.heartbeat.read = report
	a.heartbeat.mu.Unlock()
	return a.deliver(ctx, report)
}

// putKnown adds to report what the agent knows of the host with nobody to ask.
func (a *Agent) putKnown(report *manifest.Report) {
	a.heartbeat.mu.Lock()
	if a.heartbeat.contents != nil {
		contents := *a.heartbeat.contents
		contents.AgeSeconds = int(time.Since(a.heartbeat.contentsAt).Seconds())
		report.Contents = &contents
	}
	report.DataBytes = a.heartbeat.dataBytes
	a.heartbeat.mu.Unlock()
	if !report.ServicesReadAt.IsZero() {
		age := int(time.Since(report.ServicesReadAt).Milliseconds()) + 1
		report.ServicesAgeMS = &age
	}
	report.Machine = manifest.Machine(a.Machine.Read())
	a.putDeploys(report)
	if a.VMChecks != nil {
		report.VMCheck = a.VMChecks.Report()
	}
	report.AgentVersion = a.Version
	report.AgentStartedAt = a.StartedAt.UTC().Format(time.RFC3339)
	a.putBuild(report)
}

// putRead adds to report what Docker, or the driver of the host's sandboxes, is asked for: the runs, what the host
// offers them, and its GitHub runners. What got no answer is named in the report's error.
func (a *Agent) putRead(ctx context.Context, report *manifest.Report) {
	// A host without a sandbox driver takes no run.
	report.Capacity = &manifest.Capacity{HostKind: a.HostKind, PlacesByRuns: true}
	problems := []string{report.Error}
	ask := func(what string, read func(ctx context.Context) error) {
		if err := a.asking(ctx, a.dockers(what), read); err != nil {
			a.Log.Printf("report: %v", err)
			problems = append(problems, err.Error())
		}
	}
	if a.Sandboxes != nil {
		ask("list of runs", func(ctx context.Context) error { return a.putRuns(ctx, report, machine.Figures(report.Machine)) })
		ask("list of run images", func(ctx context.Context) error { return a.reportImages(ctx, report.Capacity) })
	}
	if a.githubRunners != nil {
		ask("readiness for GitHub jobs", func(ctx context.Context) error {
			report.GitHubRunner = a.githubRunners.Readiness(ctx)
			return nil
		})
		// With ctx itself: the ends of the runners it finds are waited for past the reading.
		waiting := ctx
		ask("list of GitHub runners", func(ctx context.Context) (err error) {
			report.GitHubRunners, err = a.githubRunners.ReportedWithin(waiting, ctx)
			return err
		})
	}
	report.Error = joinProblems(problems...)
}

// dockers names what is asked of the host's Docker; of a Mac, which has none for its sandboxes, of the host.
func (a *Agent) dockers(what string) string {
	if a.HostKind == "macos" {
		return "the host's " + what
	}
	return "Docker's " + what
}

func joinProblems(problems ...string) string {
	return strings.Join(slices.DeleteFunc(problems, func(problem string) bool { return problem == "" }), "; ")
}

// deliver sends report to Symphony, telling it of the reports it did not take before this one, and why the last was not:
// what kept the host silent is known only here. Its caller holds heartbeat.sending.
func (a *Agent) deliver(ctx context.Context, report manifest.Report) (channel.ReportAnswer, error) {
	sentAt := time.Now()
	a.heartbeat.mu.Lock()
	a.heartbeat.sentAt = sentAt
	report.MissedReports = a.heartbeat.missed
	a.heartbeat.mu.Unlock()
	answer, err := a.client.Report(ctx, report)
	if err == nil {
		a.reportTaken()
	} else {
		a.Log.Printf("report: %v", err)
	}
	a.heartbeat.mu.Lock()
	defer a.heartbeat.mu.Unlock()
	if err == nil {
		a.heartbeat.missed = nil
		return answer, nil
	}
	missed := manifest.MissedReports{Since: sentAt.UTC().Format(time.RFC3339)}
	if earlier := a.heartbeat.missed; earlier != nil {
		missed = *earlier
	}
	missed.Count, missed.Error = missed.Count+1, err.Error()
	a.heartbeat.missed = &missed
	return answer, err
}

// runsReported tells the runs' keepers that Symphony has what a report said of them, and what it answered.
func (a *Agent) runsReported(answer channel.ReportAnswer) {
	if a.runs != nil {
		a.runs.SetupStepsReported()
		a.runs.SetLimits(answer.VMLimits)
	}
	if ending, ok := a.Sandboxes.(passEnding); ok {
		ending.UnclosedPassesReported()
	}
	if a.keepsClaudeCode() {
		a.claudeCode.Want(answer.ClaudeCode)
	}
}

// putRuns adds to report, whose capacity is there, the host's runs and what it offers more of them.
func (a *Agent) putRuns(ctx context.Context, report *manifest.Report, figures machine.Figures) error {
	var unread error
	report.Capacity.SlotsTotal = a.slots(figures)
	if counting, ok := a.Sandboxes.(placeCounting); ok {
		places, err := counting.Places(ctx)
		if err != nil {
			unread = fmt.Errorf("the places for tickets: %w", err)
		}
		report.Capacity.SlotsTotal = places
	}
	// Every sandbox on the disk is listed; a place is used only by one with a run that is going.
	report.Capacity.Sandboxes = a.runs.SandboxKeys()
	runs, used, err := a.runs.ReportedWithPlaces(ctx, time.Now())
	report.Runs, report.Capacity.SlotsUsed = runs, used
	if figures.RAMAvailableMB > 0 {
		available := int(figures.RAMAvailableMB)
		report.Capacity.MemoryAvailableMB = &available
	}
	if offering, ok := a.Sandboxes.(capabilityOffering); ok {
		report.Capacity.Capabilities = offering.Capabilities()
	}
	if reachable, ok := a.Sandboxes.(operatorReachable); ok {
		access := reachable.OperatorAccess()
		report.OperatorAccess = &access
	}
	if ending, ok := a.Sandboxes.(passEnding); ok {
		report.UnclosedPasses = ending.UnclosedPasses()
	}
	if sharing, ok := a.Sandboxes.(desktopSharing); ok {
		report.Desktop = sharing.DesktopTurns()
	}
	return errors.Join(unread, err)
}

// reportImages adds to capacity the platform of the host's sandboxes, which picks the runner and
// the Claude Code Symphony sends, the run images the host holds, whose runs need no pull, and how
// it stands with the pinned Claude Code. What the driver
// cannot tell is left out and is the error.
func (a *Agent) reportImages(ctx context.Context, capacity *manifest.Capacity) error {
	platform, unread := HostPlatform(ctx, a.Sandboxes)
	if unread != nil {
		unread = fmt.Errorf("the host's platform: %w", unread)
	}
	capacity.Platform = platform
	if puller, ok := a.Sandboxes.(sandbox.ImagePuller); ok {
		images, err := puller.RunImages(ctx)
		if err != nil {
			unread = errors.Join(unread, fmt.Errorf("the run images: %w", err))
		}
		capacity.RunImages = images
	}
	capacity.ClaudeCode = a.claudeCode.Status()
	return unread
}

// putBuild adds to report the agent's build: its program's SHA-256 and its architecture, when the
// agent read its program at start, and whether this build runs a person's commands on the host.
func (a *Agent) putBuild(report *manifest.Report) {
	if a.Digest != "" {
		report.AgentDigest, report.AgentArch = a.Digest, selfupdate.Arch()
	}
	report.HostCommands = hostcommand.Supported
	report.VMSessions = a.takesVMSessions()
}

// desktopWatching is a sandbox driver whose VM has a desktop a person watches and takes control of.
type desktopWatching interface {
	WatchedDesktop() vmsession.Desktop
}

// sessionsInRuns is a sandbox driver whose sandboxes are VMs a person opens a session in.
type sessionsInRuns interface {
	OpenSession(ctx context.Context, box sandbox.Sandbox, opening vmsession.Opening) (vmsession.Carried, error)
}

// sessionAccount is whose login shell a session opens: root on a Linux VM, the operator's user on a Mac's, as
// `symphony host ssh` is.
func sessionAccount() string {
	if runtime.GOOS == "darwin" {
		return "symphony-operator"
	}
	return "root"
}

// setUpVMSessions readies the live sessions: on a VM that takes runs, its own; on a machine, those in the VMs of its runs.
func (a *Agent) setUpVMSessions() {
	a.vmSessions.Symphony, a.vmSessions.Log = vmsession.Channel{Client: a.client}, a.Log
	if !a.takesVMSessions() {
		return
	}
	if runs, ok := a.Sandboxes.(sessionsInRuns); ok && a.VM != nil {
		a.vmSessions.InRun = func(ctx context.Context, run string, opening vmsession.Opening) (vmsession.Carried, error) {
			key, known := a.runs.sandboxOf(run)
			if !known || a.runs.latestRun(key) != run {
				return nil, errors.New("the run is not on this Mac")
			}
			return runs.OpenSession(ctx, sandbox.Sandbox{Key: key}, opening)
		}
		return
	}
	a.vmSessions.Shell = vmsession.LoginShell(sessionAccount())
	if watching, ok := a.Sandboxes.(desktopWatching); ok {
		a.vmSessions.Desktop = watching.WatchedDesktop()
	}
}

// takesVMSessions is whether this agent opens a person's live sessions: on the VM it runs on, or in the VMs of a machine's
// runs, never on the machine itself.
func (a *Agent) takesVMSessions() bool {
	_, inRuns := a.Sandboxes.(sessionsInRuns)
	return vmsession.Supported && a.Sandboxes != nil && (a.VM == nil || inRuns)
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
