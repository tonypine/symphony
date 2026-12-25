package agent

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/githubrunner"
	"github.com/tonypine/symphony/host_agent/internal/hostvm"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/state"
	"github.com/tonypine/symphony/host_agent/internal/status"
	"github.com/tonypine/symphony/host_agent/internal/vmsession"
)

// VM is one host VM of a machine, and Fleet those beside its first: in Hyper-V on a Windows machine, in tart on a Mac.
// The agent decides the same for both; each driver only translates the steps into its hypervisor's.
type (
	VM    = hostvm.VM
	Fleet = hostvm.Fleet
)

// ErrAlreadyPaired is a pairing code typed on a machine that is paired already.
var ErrAlreadyPaired = errors.New("this machine is paired already")

// ErrNotPaired is a change asked of a machine that is not paired yet.
var ErrNotPaired = errors.New("this machine is not paired yet")

// errNoSettingsYet: the host VM is made only once a person has chosen its settings.
var errNoSettingsYet = errors.New("the host VM's settings are not chosen yet")

// PrepareRetry is the wait before a VM that could not be prepared (its network, its creation) is
// tried again. A creation that keeps failing waits twice as long after each failure in a row, at
// most MaxCreationRetry: each try clones, boots and provisions a VM for minutes.
var PrepareRetry = 5 * time.Minute

// MaxCreationRetry is the longest wait before a VM whose creation keeps failing is tried again.
var MaxCreationRetry = 6 * time.Hour

// The kind a machine's agent enrols as.
const machineKind = "machine"

// machineState is what a machine's agent keeps between passes.
type machineState struct {
	// work is the changes running beside the passes, waited for when the agent stops.
	work sync.WaitGroup

	mu sync.Mutex
	// first is the machine's first VM (Agent.VM), there from the start, made or not; others are those of its Fleet, in
	// the order they were opened.
	first  machineVM
	others []*machineVM
	// unopened are the VMs Symphony's answer named that could not be opened, by name: each report says their making
	// failed, and why, until one opens.
	unopened map[string]unopenedVM
	// updating is set while an agent.update holds the machine: no VM is opened meanwhile.
	updating bool
	// held are the VMs whose change lock an agent.update holds; only its goroutine reads them.
	held []*machineVM
	// deleted is what the machine keeps of the VMs a person deleted (deletedVMs).
	deleted state.DeletedVMs
	// paired is closed once a pairing code was traded (Pair); pairing is held while one is.
	paired  chan struct{}
	pairing sync.Mutex
	// hardwareID is which hardware the machine is; empty until it was read.
	hardwareID string
	// setup is the installed copy of the installer (keepSetupProgram).
	setup setupProgram
	// wake has the next pass run now rather than after Interval.
	wake chan struct{}
	// jobVM is what Symphony last said of a Mac's job VM; nil until it said anything.
	jobVM *channel.JobVMSettings
	// ticketVM is what Symphony last said a Mac's ticket VMs are made with; nil until it said anything.
	ticketVM *channel.TicketVMSettings
	// waitsOn is what the pass that is going asked for last and has no answer to yet, and waitsSince when; empty between
	// passes.
	waitsOn    string
	waitsSince time.Time
}

// RunMachine is a machine's agent: it waits for a pairing code typed on its setup page (or enrols
// with a token), prepares each host VM (its folder's access, its switch and NAT, the VM itself when
// there is none and its settings are chosen, its auto start: all asserted again at every start),
// then reports the VMs' states every Interval and changes one when Symphony says so (HandleVM). It decides no
// recovery itself.
func (a *Agent) RunMachine(ctx context.Context) error {
	if a.Kind == "" {
		a.Kind = machineKind
	}
	if a.Board == nil {
		a.Board = status.NewBoard(a.Version)
	}
	if err := a.awaitPairing(ctx); err != nil {
		return nil
	}
	if err := a.Start(ctx); err != nil {
		return err
	}
	a.Board.Record("Agent started", "")
	go a.watchTrial(ctx)
	var beating sync.WaitGroup
	beating.Add(1)
	go func() {
		defer beating.Done()
		a.beatBeside(ctx)
	}()
	defer beating.Wait()
	a.recoverGitHubJobs(ctx)
	// Before the first report too: a run whose VM this agent does not know yet would be said to be gone.
	a.runs.Restore(ctx)
	a.openKnownVMs()
	defer a.recordVMUsage(ctx)()
	if a.keepsClaudeCode() {
		a.machine.work.Add(1)
		go func() {
			defer a.machine.work.Done()
			a.claudeCode.Run(ctx)
		}()
	}
	var stream sync.WaitGroup
	stream.Add(1)
	go func() {
		defer stream.Done()
		_ = a.commandStream.Run(ctx, func(command commands.Command) error { return a.HandleVM(ctx, command) })
	}()
	// The command stream stops first (deferred last): it may hand the work a command until then.
	defer a.machine.work.Wait()
	defer a.vmSessions.Wait()
	defer stream.Wait()
	// The start prepares the VMs, beside the passes: a creation takes many minutes, and the machine
	// reports all the while.
	if a.isVMGone(hostvm.FirstName) {
		a.Board.FirstVMDeleted()
	}
	for _, vm := range a.vms() {
		if vm.isDeleted() {
			vm.resumeDeletion(ctx)
		} else if vm.changing.TryLock() {
			vm.prepareBeside(ctx)
		}
	}
	for {
		a.MachinePass(ctx)
		select {
		case <-ctx.Done():
			return nil
		case <-a.wakeSignal():
		case <-time.After(a.Interval):
		}
	}
}

// recovering is a machine's GitHub jobs that find, once, what an earlier agent left (jobvm.Machine.Recover).
type recovering interface{ Recover(ctx context.Context) }

// keeping is a machine's GitHub jobs that are told, at each answer, which job VMs Symphony keeps (jobvm.Machine.Keep).
type keeping interface {
	Keep(repositories []string, at time.Time)
}

// commandJobVMKeep says which repositories' job VMs the Mac keeps, the moment Symphony knows it changed: an idle job VM
// of any other repository goes at once, at no report's time. The answer to each report says the same (MachinePass), for
// a Mac whose stream was down.
const commandJobVMKeep = "job_vm.keep"

// keepJobVMs takes a job_vm.keep.
func (a *Agent) keepJobVMs(command commands.Command) error {
	jobs, ok := a.GitHubJobs.(keeping)
	if !ok {
		return commands.Decline("this machine runs no GitHub jobs")
	}
	var body struct {
		Repositories []string `json:"repositories"`
	}
	if err := json.Unmarshal(command.Data, &body); err != nil {
		return fmt.Errorf("a job_vm.keep that can't be read: %w", err)
	}
	if body.Repositories == nil {
		body.Repositories = []string{}
	}
	jobs.Keep(body.Repositories, time.Now())
	return nil
}

// fenced is a Mac's GitHub jobs, whose job VMs run behind a network fence a person installs (jobvm.Machine.Fence).
type fenced interface {
	Fence(ctx context.Context) *manifest.JobVMFence
}

// recoverGitHubJobs has the machine's GitHub jobs find what an earlier agent left, before the first report: its job VMs
// and their runners, each silent one given a bounded wait. ctx is the agent's life, which they keep working in.
func (a *Agent) recoverGitHubJobs(ctx context.Context) {
	if jobs, ok := a.GitHubJobs.(recovering); ok {
		jobs.Recover(ctx)
	}
}

// Paired is whether the machine holds its identity: paired, or enrolled with a token.
func (a *Agent) Paired() bool {
	_, ok, err := state.Load(a.StateDir)
	return ok && err == nil
}

// Pair trades the pairing code a person typed on the machine's setup page for the machine's
// identity, kept in a file only its owner reads, with what the machine is (its name, its agent's
// version, its cores, memory and free disk) and keeps the host VM's settings Symphony answers. An
// agent waiting to start (RunMachine) goes on at once. The code is not logged.
func (a *Agent) Pair(ctx context.Context, code string) error {
	a.machine.pairing.Lock()
	defer a.machine.pairing.Unlock()
	if a.Paired() {
		return ErrAlreadyPaired
	}
	url, err := readText(filepath.Join(a.ConfigDir, "url"))
	if err != nil {
		return err
	}
	if err := a.loadTrust(); err != nil {
		return err
	}
	name, err := a.Hostname()
	if err != nil {
		return err
	}
	figures := a.Machine.Read()
	facts := channel.MachineFacts{Name: name, AgentVersion: a.Version, CPUCores: figures.VCPU, MemoryGB: figures.RAMGB, DiskFreeGB: figures.DiskFreeGB}
	pairing, err := a.channel(url, "").Pair(ctx, code, facts)
	if err != nil {
		return err
	}
	if err := state.Save(a.StateDir, state.Enrolled{HostID: pairing.HostID, Credential: pairing.Credential}); err != nil {
		return err
	}
	a.firstVM().keepSettings(pairing.VMSettings)
	a.Log.Printf("paired as %s, machine %s", name, pairing.HostID)
	if a.Board != nil {
		a.Board.WaitingForPairing(false)
		a.Board.Record("Paired with Symphony", "")
	}
	close(a.pairedSignal())
	return nil
}

// VMSettings is what Symphony last said of the first host VM's settings; nil before it said anything.
func (a *Agent) VMSettings() *channel.VMSettings {
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	return a.machine.first.settings
}

// ChangeVMSettings asks Symphony to give the host VM settings, as a person on the machine's setup
// page chose them: Symphony keeps them (the first ones at once, a VM is then made) and applies a
// change once the VM holds no run.
func (a *Agent) ChangeVMSettings(ctx context.Context, settings channel.Settings) error {
	a.machine.mu.Lock()
	client, hostID := a.client, a.machine.first.hostID
	a.machine.mu.Unlock()
	if client == nil {
		return ErrNotPaired
	}
	answer, err := client.ChangeVMSettings(ctx, hostID, settings)
	if err != nil {
		return err
	}
	a.firstVM().keepSettings(&answer)
	return nil
}

func (a *Agent) pairedSignal() chan struct{} {
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	if a.machine.paired == nil {
		a.machine.paired = make(chan struct{})
	}
	return a.machine.paired
}

func (a *Agent) wakeSignal() chan struct{} {
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	if a.machine.wake == nil {
		a.machine.wake = make(chan struct{}, 1)
	}
	return a.machine.wake
}

// WakeUp has the next pass run now; a wake already waiting is enough.
func (a *Agent) WakeUp() {
	select {
	case a.wakeSignal() <- struct{}{}:
	default:
	}
}

// awaitPairing waits for a pairing code typed on the setup page (Pair), when the machine holds no
// identity and was given no enrolment token.
func (a *Agent) awaitPairing(ctx context.Context) error {
	if a.Paired() {
		return nil
	}
	if _, err := os.Stat(filepath.Join(a.ConfigDir, "enrolment-token")); err == nil {
		return nil
	}
	a.Log.Printf("waiting for a pairing code on http://%s/setup", status.Address)
	a.Board.WaitingForPairing(true)
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-a.pairedSignal():
		return nil
	}
}

// errNoMachineID: the machine's identity names no host, so no VM can be told apart as its own.
var errNoMachineID = errors.New("the machine's identity names no host: pair the machine again")

// machineID is the machine's own host, as Symphony made it at pairing (or enrolment).
func (a *Agent) machineID() string {
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	return a.hostID
}

// answerTimeout is how long the hypervisor or Docker has to answer one question before the report goes on without the answer.
const answerTimeout = time.Minute

// asking runs ask, which asks the hypervisor or Docker for what: with answerTimeout to answer, and with what it waits on
// known to the reports sent meanwhile (ReportBeside). The error names what when no answer came in that time.
func (a *Agent) asking(ctx context.Context, what string, ask func(ctx context.Context) error) error {
	ctx, cancel := context.WithTimeout(ctx, a.answerWithin())
	defer cancel()
	a.waitsOn(what)
	defer a.waitsOn("")
	err := ask(ctx)
	if errors.Is(ctx.Err(), context.DeadlineExceeded) {
		return fmt.Errorf("no answer in %s for %s", a.answerWithin(), what)
	}
	return err
}

// askingLogged is asking for what comes after the report, whose unanswered questions the next pass asks again.
func (a *Agent) askingLogged(ctx context.Context, what string, ask func(ctx context.Context)) {
	if err := a.asking(ctx, what, func(ctx context.Context) error { ask(ctx); return nil }); err != nil {
		a.Log.Printf("%v", err)
	}
}

func (a *Agent) answerWithin() time.Duration {
	if a.AnswerTimeout > 0 {
		return a.AnswerTimeout
	}
	return answerTimeout
}

func (a *Agent) waitsOn(what string) {
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	a.machine.waitsOn, a.machine.waitsSince = what, time.Now()
}

// describeWait is what the report being read waits on, and since when; empty for none.
func (a *Agent) describeWait() string {
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	if a.machine.waitsOn == "" {
		return ""
	}
	return fmt.Sprintf("the agent has waited since %s for %s", a.machine.waitsSince.UTC().Format(time.RFC3339), a.machine.waitsOn)
}

// silentPasses is how many Intervals may go by with no report before the host is reported beside what waits.
const silentPasses = 2

// beatBeside runs ReportBeside every Interval until ctx ends.
func (a *Agent) beatBeside(ctx context.Context) {
	a.heartbeat.mu.Lock()
	a.heartbeat.sentAt = time.Now()
	a.heartbeat.mu.Unlock()
	for {
		select {
		case <-ctx.Done():
			return
		case <-time.After(a.Interval):
			a.ReportBeside(ctx, time.Now())
		}
	}
}

// ReportBeside reports the host when no report was sent for silentPasses Intervals at now, whatever a pass or a report being
// read waits on: what the last report read, and what is waited on now as the error. It says nothing of the runs and the
// GitHub runners: one that came or went since that report would be told wrong.
func (a *Agent) ReportBeside(ctx context.Context, now time.Time) {
	a.heartbeat.sending.Lock()
	defer a.heartbeat.sending.Unlock()
	a.heartbeat.mu.Lock()
	due := now.Sub(a.heartbeat.sentAt) >= silentPasses*a.Interval
	a.heartbeat.mu.Unlock()
	if !due {
		return
	}
	report := a.lastRead()
	report.Error = joinProblems(report.Error, a.describeWait())
	if a.githubRunners != nil {
		report.GitHubRunner = &manifest.GitHubRunnerReadiness{Problem: "The host's agent has not looked at its GitHub runners since its last report."}
	}
	answer, err := a.deliver(ctx, report)
	if a.VM != nil {
		a.Board.Reported(err, (*status.HostVM)(answer.HostVM))
	}
}

// lastRead is a report of what the agent knows now with nobody to ask, and of what the last report read.
func (a *Agent) lastRead() manifest.Report {
	a.heartbeat.mu.Lock()
	read, report := a.heartbeat.read, a.heartbeat.passReport()
	a.heartbeat.mu.Unlock()
	if a.VM != nil {
		report = a.machineReport()
		report.HostVM, report.HostVMs, report.HardwareID, report.Error = read.HostVM, read.HostVMs, read.HardwareID, read.Error
		report.MacosVMs, report.MacosImage, report.JobVMFence = read.MacosVMs, read.MacosImage, read.JobVMFence
	} else {
		a.putKnown(&report)
	}
	report.OperatorAccess, report.UnclosedPasses, report.Desktop = read.OperatorAccess, read.UnclosedPasses, read.Desktop
	report.Capacity = a.lastCapacity(read.Capacity)
	return report
}

// lastCapacity is read, the capacity the last report read, with the sandboxes on the disk now: Symphony takes one that is
// not listed for gone. Nil on a machine that takes no runs.
func (a *Agent) lastCapacity(read *manifest.Capacity) *manifest.Capacity {
	if a.Sandboxes == nil {
		return read
	}
	kept := manifest.Capacity{HostKind: a.HostKind, PlacesByRuns: true}
	if read != nil {
		kept = *read
	}
	kept.Sandboxes = a.runs.SandboxKeys()
	return &kept
}

// machineReport is what every report of a machine says, with nothing asked of its hypervisor.
func (a *Agent) machineReport() manifest.Report {
	report := manifest.Report{
		Status:         manifest.StatusLive,
		Services:       map[string]string{},
		Machine:        manifest.Machine(a.Machine.Read()),
		AgentVersion:   a.Version,
		AgentStartedAt: a.StartedAt.UTC().Format(time.RFC3339),
		DeletesVMs:     true,
		FirstVMDeleted: a.isVMGone(hostvm.FirstName),
	}
	a.putBuild(&report)
	return report
}

// deliverPass sends a pass's report, and keeps of it what a heartbeat repeats (ReportBeside): how a VM's last commands
// ended is told once.
func (a *Agent) deliverPass(ctx context.Context, report manifest.Report) (channel.ReportAnswer, error) {
	a.heartbeat.sending.Lock()
	defer a.heartbeat.sending.Unlock()
	last := report
	last.HostVM = withoutCommands(report.HostVM)
	vms := []manifest.HostVM{}
	for i := range *report.HostVMs {
		vms = append(vms, *withoutCommands(&(*report.HostVMs)[i]))
	}
	last.HostVMs = &vms
	a.heartbeat.mu.Lock()
	a.heartbeat.read = last
	a.heartbeat.mu.Unlock()
	return a.deliver(ctx, report)
}

func withoutCommands(vm *manifest.HostVM) *manifest.HostVM {
	if vm == nil {
		return nil
	}
	kept := *vm
	kept.LastCommand, kept.EarlierFailures = nil, nil
	return &kept
}

// MachinePass prepares again each VM that is due, then reports the machine and its VMs' states,
// and keeps what Symphony answers for the status page and the tray.
func (a *Agent) MachinePass(ctx context.Context) {
	vms := a.vms()
	for _, vm := range vms {
		a.machine.mu.Lock()
		due := !vm.prepared && !time.Now().Before(vm.nextPrepare)
		a.machine.mu.Unlock()
		// A change in progress (a recreate, a creation) is not waited for: the pass reports meanwhile.
		if due && !vm.isDeleted() && vm.changing.TryLock() {
			vm.prepareBeside(ctx)
		}
	}

	seen := make([]manifest.HostVM, len(vms))
	foreign := make([]hostvm.Owner, len(vms))
	var first *manifest.HostVM
	reported := []manifest.HostVM{}
	for i, vm := range vms {
		// What a look had no answer to is the VM's own error (vmErrors).
		_ = a.asking(ctx, "the state of the host VM "+vm.name, func(ctx context.Context) error {
			seen[i], foreign[i] = vm.look(ctx)
			return nil
		})
		if a.isVMGone(vm.name) {
			// It went while it was looked at.
			a.dropVM(vm)
			continue
		}
		if vm.isFirst() {
			first = &seen[i]
		}
		reported = append(reported, seen[i])
	}
	reported = append(append(reported, a.goneVMs()...), a.unopenedVMs()...)
	figures := a.Machine.Read()
	report := a.machineReport()
	report.Machine, report.HostVM, report.HostVMs = manifest.Machine(figures), first, &reported
	unread := a.asking(ctx, "the machine's hardware", func(ctx context.Context) error {
		report.HardwareID = a.hardwareID(ctx)
		return nil
	})
	report.Error = a.vmErrors(vms)
	if unread != nil {
		report.Error = joinProblems(report.Error, unread.Error())
	}
	a.waitsOn("its runs, its GitHub jobs and the VMs of both")
	if a.Sandboxes != nil {
		report.Capacity = &manifest.Capacity{HostKind: a.HostKind, PlacesByRuns: true}
		if err := errors.Join(a.putRuns(ctx, &report, figures), a.reportImages(ctx, report.Capacity)); err != nil {
			a.Log.Printf("report: %v", err)
			report.Error = joinProblems(report.Error, err.Error())
		}
	}
	if a.githubRunners != nil {
		report.GitHubRunner = a.githubRunners.Readiness(ctx)
		report.GitHubRunners = a.githubRunners.Reported(ctx)
	}
	if fence, ok := a.GitHubJobs.(fenced); ok {
		report.JobVMFence = fence.Fence(ctx)
	}
	a.putMacosVMs(ctx, &report)
	a.waitsOn("")
	vmUsageAccepted := a.putVMUsage(&report)
	answer, err := a.deliverPass(ctx, report)
	a.Board.Reported(err, (*status.HostVM)(answer.HostVM))
	if err != nil {
		return
	}
	vmUsageAccepted()
	a.runsReported(answer)
	a.waitsOn("the removal of its ended GitHub runners")
	// Before the ended runners are removed: whether their job VM stays is the answer's to say.
	if jobs, ok := a.GitHubJobs.(keeping); ok {
		jobs.Keep(answer.JobVMKeep, time.Now())
	}
	if a.githubRunners != nil {
		a.githubRunners.Taken(ctx, report.GitHubRunners)
	}
	a.waitsOn("")
	a.keepJobVMSettings(answer.JobVM)
	a.keepTicketVMSettings(answer.TicketVM)
	for i, vm := range vms {
		if vm.isDeleted() {
			continue
		}
		summary, settings := answer.HostVM, answer.VMSettings
		if !vm.isFirst() {
			summary, settings = nil, nil
			if found := answeredVM(answer, vm.name); found != nil {
				summary, settings = &found.HostVMSummary, found.VMSettings
			}
			a.Board.HeardOfOtherVM(vm.name, (*status.HostVM)(summary))
		}
		a.askingLogged(ctx, "a change of the host VM "+vm.name, func(ctx context.Context) { vm.heard(ctx, seen[i], foreign[i], summary, settings) })
	}
	a.askingLogged(ctx, "the state of the host VM "+hostvm.FirstName, func(ctx context.Context) { a.settleDeletions(ctx, answer) })
	a.openAnsweredVMs(answer)
	a.keepSetupProgram(ctx, answer.InstallerSHA256)
}

// JobVMSettings is what Symphony last said of the machine's job VM (package jobvm); nil before it said anything.
func (a *Agent) JobVMSettings() *channel.JobVMSettings {
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	return a.machine.jobVM
}

// TicketVMSettings is what Symphony last said the machine's ticket VMs are made with (package ticketvm); nil before it said
// anything.
func (a *Agent) TicketVMSettings() *channel.TicketVMSettings {
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	return a.machine.ticketVM
}

// keepTicketVMSettings keeps what a report's answer said of the ticket VMs; an answer that says nothing leaves the last.
func (a *Agent) keepTicketVMSettings(settings *channel.TicketVMSettings) {
	if settings == nil {
		return
	}
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	a.machine.ticketVM = settings
}

// resized is a machine's GitHub jobs that are told when Symphony said other settings of the job VM
// (jobvm.Machine.SettingsChanged): a start that waits for a slot takes one that was added then.
type resized interface{ SettingsChanged() }

// keepJobVMSettings keeps what a report's answer said of the job VM; an answer that says nothing leaves the last. The
// machine's GitHub jobs are told of settings that are not the last ones, once they are kept.
func (a *Agent) keepJobVMSettings(settings *channel.JobVMSettings) {
	if settings == nil {
		return
	}
	a.machine.mu.Lock()
	last := a.machine.jobVM
	a.machine.jobVM = settings
	a.machine.mu.Unlock()
	if jobs, ok := a.GitHubJobs.(resized); ok && (last == nil || *last != *settings) {
		jobs.SettingsChanged()
	}
}

// vmErrors is why VMs could not be prepared, or opened, each other than the first by its name.
func (a *Agent) vmErrors(vms []*machineVM) string {
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	var found []string
	for _, vm := range vms {
		if vm.lastError != "" {
			found = append(found, vm.label(vm.lastError))
		}
		if vm.lookError != "" && !strings.Contains(vm.lastError, vm.lookError) {
			found = append(found, vm.label(vm.lookError))
		}
	}
	for _, name := range slices.Sorted(maps.Keys(a.machine.unopened)) {
		found = append(found, name+": "+a.machine.unopened[name].why)
	}
	return strings.Join(found, "; ")
}

func answeredVM(answer channel.ReportAnswer, name string) *channel.HostVMAnswer {
	for i := range answer.HostVMs {
		if answer.HostVMs[i].Name == name {
			return &answer.HostVMs[i]
		}
	}
	return nil
}

// hardwareID is the machine's hardware, read once; empty while it can't be.
func (a *Agent) hardwareID(ctx context.Context) string {
	a.machine.mu.Lock()
	known := a.machine.hardwareID
	a.machine.mu.Unlock()
	if known != "" {
		return known
	}
	found, err := a.VM.Hardware(ctx)
	if err != nil {
		a.Log.Printf("%v", err)
		return ""
	}
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	a.machine.hardwareID = found
	return found
}

// HandleVM takes one command of the machine's stream: one for a VM (vm.create, vm.restart, vm.stop, vm.start,
// vm.recreate, vm.delete, or vm.reconfigure with the settings to give it), carried out on the VM it names (vmOf) beside the passes, in the order they came,
// one change of a VM at a time, with Symphony's reason on the status page; or agent.update (Update), declined while a
// change of a VM is going or a GitHub job runs; or agent.address (MoveAddress); or github_runner.start and
// github_runner.stop, for a Mac's job VMs (githubrunner.Runners.Handle: a stop that says "untrusted", its job having run
// code that is not its repository's, has the job VM spent and its cache disk deleted with it, jobvm.Machine.Distrust),
// and job_vm.keep (keepJobVMs) and job_vm.delete (deleteJobVM). Symphony sends named_vm.* for any VM but the
// first: an agent that knows one VM refuses those, where it would do a vm.* to the one it has. The command is acked when
// taken; how it ended goes to Symphony with the next report. A run's commands go to its runs (Runs.Handle) on a Mac, whose
// tickets' VMs are its sandboxes; any other machine refuses them, as every machine does any other command.
func (a *Agent) HandleVM(ctx context.Context, command commands.Command) error {
	switch command.Type {
	case commandAgentUpdate:
		return a.Update(ctx, command, a.holdMachineForUpdate, a.releaseMachine)
	case commandAgentAddress:
		return a.MoveAddress(command)
	case githubrunner.StartType, githubrunner.StopType:
		if a.githubRunners == nil {
			return commands.Decline("this machine runs no GitHub jobs")
		}
		return a.githubRunners.Handle(ctx, command)
	case commandJobVMKeep:
		return a.keepJobVMs(command)
	case commandJobVMDelete:
		return a.deleteJobVM(command)
	case vmsession.Type:
		if !a.takesVMSessions() {
			return commands.Decline("no session opens on this machine: it takes no runs")
		}
		return a.vmSessions.Start(ctx, command)
	}
	if a.Sandboxes != nil && isRunCommand(command.Type) {
		return a.runs.Handle(ctx, command)
	}
	step, isNamed := strings.CutPrefix(command.Type, "named_")
	switch step {
	case "vm.create", "vm.restart", "vm.stop", "vm.start", "vm.recreate", "vm.reconfigure", commandVMDelete:
	default:
		return fmt.Errorf("a machine takes no %s", command.Type)
	}
	var body vmCommand
	_ = json.Unmarshal(command.Data, &body)
	body.isNamed = isNamed
	if step == commandVMDelete {
		return a.takeDeletion(ctx, body)
	}
	vm, err := a.vmOf(ctx, step, body)
	if err != nil {
		return commands.Decline(err.Error())
	}
	vm.record("Symphony asked: "+step, body.Reason)
	received := time.Now()
	before, done := vm.takeTurn()
	a.machine.work.Add(1)
	go func() {
		defer a.machine.work.Done()
		// The pass is woken once the change is over and changing is free: it reports what the
		// change did, and makes a VM it left missing at once when new settings made that due.
		defer a.WakeUp()
		// A stop sent right after a start is carried out after it, not before.
		if before != nil {
			<-before
		}
		defer close(done)
		vm.changing.Lock()
		defer vm.changing.Unlock()
		// A VM made while the recreate waited (the start's replacement) is the new VM it asked for.
		if step == "vm.recreate" && vm.madeVMSince(received) {
			vm.recordOutcome(step, body.StepID, nil)
			vm.record("Left the host VM as it is: it was made after Symphony asked", body.Reason)
			return
		}
		// A person stopped the VM after the restart was asked: it stays stopped.
		if step == "vm.restart" && vm.stoppedVMSince(received) {
			vm.recordOutcome(step, body.StepID, errStopped)
			vm.record("Left the host VM stopped: a person stopped it after Symphony asked for the restart", body.Reason)
			return
		}
		vm.change(ctx, step, body.StepID, body.Reason, body.Settings)
	}()
	return nil
}
