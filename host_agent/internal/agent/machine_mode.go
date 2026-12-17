package agent

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/hostvm"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/state"
	"github.com/tonypine/symphony/host_agent/internal/status"
)

// VM is the host VM a machine's agent owns: hostvm.VM on a Windows machine, tart.VM on a Mac. The
// agent decides the same for both; each driver only translates the steps into its hypervisor's.
type VM interface {
	// GuestPlatform is the platform the VM runs (hostvm.PlatformLinux, hostvm.PlatformMacOS), which
	// the VM's enrolment is asked for.
	GuestPlatform() string
	LockDown(ctx context.Context) error
	EnsureNetwork(ctx context.Context) error
	EnsureAutoStart(ctx context.Context) error
	// FetchImage downloads the image the VM is made from, once; it runs before the VM's enrolment is
	// asked for, so the host's first boot is not timed while it downloads.
	FetchImage(ctx context.Context) error
	Inspect(ctx context.Context) (hostvm.State, error)
	Create(ctx context.Context, userData string, settings hostvm.Settings, owner hostvm.Owner) error
	Restart(ctx context.Context) error
	// Create makes the VM where there is none, or where there is one whose making never ended.
	// Recreate erases the one there is, whatever it holds: only with Symphony's yes (recreate).
	Recreate(ctx context.Context, userData string, settings hostvm.Settings, owner hostvm.Owner) error
	// SetOwner gives the VM another pairing made to owner, whole, and Finished ends a making left noted.
	SetOwner(ctx context.Context, owner hostvm.Owner) error
	Finished() error
	// Hardware is which hardware the machine is, the same through a new pairing.
	Hardware(ctx context.Context) (string, error)
	Reconfigure(ctx context.Context, settings hostvm.Settings) error
	RemoveSeed(ctx context.Context) error
}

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

// machineState is what a machine's agent keeps of its VM between passes.
type machineState struct {
	// changing is held while the VM is prepared, restarted or recreated: one change at a time.
	changing sync.Mutex
	// work is the changes running beside the passes, waited for when the agent stops.
	work sync.WaitGroup

	mu          sync.Mutex
	prepared    bool
	nextPrepare time.Time
	lastError   string
	// lastCommand is how the last vm.restart or vm.recreate ended, until a report has carried it.
	lastCommand *manifest.HostVMCommand
	// seedPending: the VM may still hold its cloud-init seed, removed once its host has reported
	// after it was made (hostReported). reportBaseline is the host's last report Symphony answered
	// first after that; nil until an answer is read.
	seedPending    bool
	reportBaseline *string
	hostReported   bool
	// madeAt is when this agent last made the VM (created or replaced it); zero before it did.
	madeAt time.Time
	// creating is set while this agent creates (or recreates) the VM: until the creation ends, a
	// Mac's VM has no owner file yet and is this machine's all the same.
	creating bool
	// failedCreations is how many creations of the VM (a create or a recreate) failed in a row since
	// the last that worked.
	failedCreations int
	// settings is what Symphony last said of the host VM's settings: at pairing, in a report's
	// answer, in the answer to a change; nil before it has said anything.
	settings *channel.VMSettings
	// paired is closed once a pairing code was traded (Pair); pairing is held while one is.
	paired  chan struct{}
	pairing sync.Mutex
	// hardwareID is which hardware the machine is; empty until it was read.
	hardwareID string
	// setup is the installed copy of the installer (keepSetupProgram).
	setup setupProgram
	// wake has the next pass run now rather than after Interval.
	wake chan struct{}
}

// RunMachine is a machine's agent: it waits for a pairing code typed on its setup page (or enrols
// with a token), prepares the host VM (its folder's access, its switch and NAT, the VM itself when
// there is none and its settings are chosen, its auto start: all asserted again at every start),
// then reports the VM's state every Interval and restarts, recreates or reconfigures it when
// Symphony says so (vm.restart, vm.recreate, vm.reconfigure on the command stream). It decides no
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
	var stream sync.WaitGroup
	stream.Add(1)
	go func() {
		defer stream.Done()
		_ = a.commandStream.Run(ctx, func(command commands.Command) error { return a.HandleVM(ctx, command) })
	}()
	// The command stream stops first (deferred last): it may hand the work a command until then.
	defer a.machine.work.Wait()
	defer stream.Wait()
	// The start prepares the VM, beside the passes: a creation takes many minutes, and the machine
	// reports all the while.
	a.machine.changing.Lock()
	a.prepareBeside(ctx)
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
	a.keepSettings(pairing.VMSettings)
	a.Log.Printf("paired as %s, machine %s", name, pairing.HostID)
	if a.Board != nil {
		a.Board.WaitingForPairing(false)
		a.Board.Record("Paired with Symphony", "")
	}
	close(a.pairedSignal())
	return nil
}

// VMSettings is what Symphony last said of the host VM's settings; nil before it said anything.
func (a *Agent) VMSettings() *channel.VMSettings {
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	return a.machine.settings
}

// ChangeVMSettings asks Symphony to give the host VM settings, as a person on the machine's setup
// page chose them: Symphony keeps them (the first ones at once, a VM is then made) and applies a
// change once the VM holds no run.
func (a *Agent) ChangeVMSettings(ctx context.Context, settings channel.Settings) error {
	a.machine.mu.Lock()
	client := a.client
	a.machine.mu.Unlock()
	if client == nil {
		return ErrNotPaired
	}
	answer, err := client.ChangeVMSettings(ctx, settings)
	if err != nil {
		return err
	}
	a.keepSettings(&answer)
	return nil
}

// keepSettings keeps what Symphony said of the host VM's settings, for the setup page, the status
// page and the VM's creation. Chosen settings that change while the VM is not made (the first ones,
// or new ones after creations failed) have it made at once.
func (a *Agent) keepSettings(settings *channel.VMSettings) {
	if settings == nil {
		return
	}
	a.machine.mu.Lock()
	retry := a.retryCreationOnNewSettings(settings.Current)
	a.machine.settings = settings
	a.machine.mu.Unlock()
	if a.Board != nil {
		a.Board.SawSettings(settings)
	}
	if retry {
		a.wakeUp()
	}
}

// retryCreationOnNewSettings answers whether next, the settings Symphony says the VM has, are new
// while the VM is not prepared: then the creation is due at once, its backoff forgotten, since the
// settings may be what failed it (a disk too large for the machine). The caller holds machine.mu
// and wakes the agent when it answers true (HandleVM does, for a vm.reconfigure).
func (a *Agent) retryCreationOnNewSettings(next *channel.Settings) bool {
	if next == nil || a.machine.prepared {
		return false
	}
	if kept := a.machine.settings; kept != nil && kept.Current != nil && *kept.Current == *next {
		return false
	}
	a.machine.nextPrepare, a.machine.failedCreations = time.Time{}, 0
	return true
}

// currentSettings are the settings the host VM has (or is made with).
func (a *Agent) currentSettings() (hostvm.Settings, error) {
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	if a.machine.settings == nil || a.machine.settings.Current == nil {
		return hostvm.Settings{}, errNoSettingsYet
	}
	return hostvm.Settings(*a.machine.settings.Current), nil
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

// wakeUp has the next pass run now; a wake already waiting is enough.
func (a *Agent) wakeUp() {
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

// PrepareVM locks down the VM's folder, asserts the VM's network, creates the VM when there is none
// (with a fresh enrolment of its host from Symphony), replaces one whose making never ended the same way,
// when Symphony agrees that nothing lives on it, and asserts the auto start of the VM made for this
// machine. Any other VM or disk is kept: what it holds is not known here. The caller holds machine.changing. A failure is reported
// and tried again after PrepareRetry; a failed creation after its backoff (countFailedCreation).
func (a *Agent) PrepareVM(ctx context.Context) {
	err := a.prepareVM(ctx)
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	a.machine.prepared = err == nil
	if errors.Is(err, errNoSettingsYet) {
		// Prepared again at the next pass, or at once when the settings are chosen.
		a.machine.nextPrepare, a.machine.lastError = time.Time{}, ""
		a.Board.SawVMError("")
		return
	}
	if err != nil {
		wait, counted := a.waitAfterFailure(err)
		switch {
		case counted:
			err = fmt.Errorf("%w (try %d in a row that failed; next try in %s)", err, a.machine.failedCreations, wait)
			a.machine.nextPrepare = time.Now().Add(wait)
		case wait == 0:
			err = fmt.Errorf("%w (the settings changed meanwhile; next try now, with them)", err)
			a.machine.nextPrepare = time.Time{}
		default:
			a.machine.nextPrepare = time.Now().Add(wait)
		}
		a.machine.lastError = err.Error()
		a.Board.SawVMError(err.Error())
		a.Log.Printf("host VM: %v; again in %s", err, wait)
		a.Board.Record("Could not prepare the host VM: "+err.Error(), "")
		return
	}
	a.machine.lastError = ""
	a.Board.SawVMError("")
	// A VM made before this start is waited for as one made now: its report, then its seed's removal.
	a.awaitHostReport()
}

// awaitHostReport waits for the host to report after now: until then the host VM has not reported
// since it was made, and then its seed is removed. The caller holds machine.mu.
func (a *Agent) awaitHostReport() {
	a.machine.seedPending, a.machine.reportBaseline, a.machine.hostReported = true, nil, false
	a.Board.SawHostVMReport(false)
}

// creationError is a creation of the VM (a create or a recreate) that failed: tried again after a
// backoff, not PrepareRetry. settings are those it made the VM with.
type creationError struct {
	err      error
	settings hostvm.Settings
}

func (e *creationError) Error() string { return e.err.Error() }
func (e *creationError) Unwrap() error { return e.err }

// waitAfterFailure is how long the VM waits to be prepared again after err, and whether err is
// one more creation failed in a row. A creation whose settings are no longer the VM's (new ones
// came while it ran) counts for nothing: the new settings are tried at once (wait 0). The caller
// holds machine.mu.
func (a *Agent) waitAfterFailure(err error) (time.Duration, bool) {
	var failed *creationError
	if !errors.As(err, &failed) {
		return PrepareRetry, false
	}
	if kept := a.machine.settings; kept != nil && kept.Current != nil && hostvm.Settings(*kept.Current) != failed.settings {
		return 0, false
	}
	return a.countFailedCreation(), true
}

// countFailedCreation counts one more creation failed in a row and answers the wait before the
// next: PrepareRetry, doubled for each earlier failure in the row, at most MaxCreationRetry. The
// caller holds machine.mu.
func (a *Agent) countFailedCreation() time.Duration {
	a.machine.failedCreations++
	wait := PrepareRetry
	for range a.machine.failedCreations - 1 {
		if wait >= MaxCreationRetry/2 {
			return MaxCreationRetry
		}
		wait *= 2
	}
	return min(wait, MaxCreationRetry)
}

// errNoMachineID: the machine's identity names no host, so no VM can be told apart as its own.
var errNoMachineID = errors.New("the machine's identity names no host: pair the machine again")

// errAnotherPairingsVM: Symphony gives the VM to this machine when it knows its host (adopt); else only a
// person knows whether it may go.
var errAnotherPairingsVM = errors.New("the host VM on this machine was not made for this pairing and may hold an environment's data, so it is kept: Recreate… beside this machine in Symphony's settings erases it and makes a new one")

func (a *Agent) prepareVM(ctx context.Context) error {
	machineID := a.machineID()
	if machineID == "" {
		return errNoMachineID
	}
	if err := a.VM.LockDown(ctx); err != nil {
		return err
	}
	if err := a.VM.EnsureNetwork(ctx); err != nil {
		return err
	}
	state, err := a.VM.Inspect(ctx)
	if err != nil {
		return err
	}
	if state.Exists && state.Owner.MachineID != "" {
		return a.keepWholeVM(ctx, state, machineID)
	}
	switch {
	case state.Unfinished:
	case state.Exists:
		return errAnotherPairingsVM
	case state.LeftDisk != "":
		return &hostvm.ErrKept{What: "a host VM's disk, " + state.LeftDisk + ","}
	}
	settings, err := a.currentSettings()
	if err != nil {
		return err
	}
	if state.Exists {
		a.Board.Doing("Replacing VM")
	} else {
		a.Board.Doing("Creating VM")
	}
	defer a.Board.Doing("")
	if err := a.VM.FetchImage(ctx); err != nil {
		return err
	}
	a.Board.AtVMStage(hostvm.StagePrepare, 0, 0)
	making := channel.Making{What: channel.MakingNew}
	if state.Exists || state.LeftDisk != "" {
		making.What = channel.MakingOver
	}
	enrolment, err := a.client.HostVMEnrolment(ctx, a.VM.GuestPlatform(), making)
	if err != nil {
		return fmt.Errorf("the host VM's enrolment: %w", err)
	}
	owner := hostvm.Owner{MachineID: machineID, HostID: enrolment.HostID}
	defer a.markCreating()()
	if !state.Exists {
		if err := a.VM.Create(ctx, enrolment.UserData, settings, owner); err != nil {
			return &creationError{err, settings}
		}
		a.madeVM()
		a.Log.Printf("created the host VM for host %s", enrolment.HostID)
		a.Board.Record("Created the host VM", "")
		return nil
	}
	if err := a.VM.Recreate(ctx, enrolment.UserData, settings, owner); err != nil {
		return &creationError{err, settings}
	}
	a.madeVM()
	a.Log.Printf("replaced a host VM that was never finished with one for host %s", enrolment.HostID)
	a.Board.Record("Replaced the host VM", "It was never finished.")
	return nil
}

// keepWholeVM prepares a VM that names its owner: it is whole, whatever its making left noted (an erasing that
// was cut short before it removed the VM notes it too), so it is never made over. This machine's starts with it,
// and runs again if the erasing stopped it.
func (a *Agent) keepWholeVM(ctx context.Context, state hostvm.State, machineID string) error {
	if state.Unfinished {
		if err := a.VM.Finished(); err != nil {
			return err
		}
	}
	if state.Owner.MachineID != machineID {
		return errAnotherPairingsVM
	}
	if err := a.VM.EnsureAutoStart(ctx); err != nil {
		return err
	}
	if state.Unfinished && state.State != "Running" {
		return a.VM.Restart(ctx)
	}
	return nil
}

// prepareBeside prepares the VM (PrepareVM) beside the passes, which go on reporting, and wakes
// them once it is done, so the next report says how it went. The caller holds machine.changing,
// which it hands over: it is released when the preparation ends. The agent's stop waits for it.
func (a *Agent) prepareBeside(ctx context.Context) {
	a.machine.work.Add(1)
	go func() {
		defer a.machine.work.Done()
		a.PrepareVM(ctx)
		a.machine.changing.Unlock()
		a.wakeUp()
	}()
}

// isCreating is whether this agent is creating the VM now.
func (a *Agent) isCreating() bool {
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	return a.machine.creating
}

// markCreating marks the VM as being created by this agent, until the function it answers is called.
func (a *Agent) markCreating() (done func()) {
	a.machine.mu.Lock()
	a.machine.creating = true
	a.machine.mu.Unlock()
	return func() {
		a.machine.mu.Lock()
		a.machine.creating = false
		a.machine.mu.Unlock()
	}
}

// madeVM records that the VM was made (created or replaced) now: no creation failed since.
func (a *Agent) madeVM() {
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	a.machine.madeAt = time.Now()
	a.machine.failedCreations = 0
}

// madeVMSince is whether the VM was made after since.
func (a *Agent) madeVMSince(since time.Time) bool {
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	return a.machine.madeAt.After(since)
}

// machineID is the machine's own host, as Symphony made it at pairing (or enrolment).
func (a *Agent) machineID() string {
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	return a.hostID
}

// MachinePass prepares the VM again when it is due, then reports the machine and its VM's state,
// and keeps what Symphony answers for the status page and the tray.
func (a *Agent) MachinePass(ctx context.Context) {
	a.machine.mu.Lock()
	due := !a.machine.prepared && !time.Now().Before(a.machine.nextPrepare)
	a.machine.mu.Unlock()
	// A change in progress (a recreate, a creation) is not waited for: the pass reports meanwhile.
	if due && a.machine.changing.TryLock() {
		a.prepareBeside(ctx)
	}

	hostVM := manifest.HostVM{State: "Missing"}
	// A creation may end while the VM is inspected: one that ran before or after it still owns the
	// VM that Inspect saw without an owner.
	creating := a.isCreating()
	state, err := a.VM.Inspect(ctx)
	creating = a.isCreating() || creating
	ownerID := a.machineID()
	var foreign hostvm.Owner
	switch {
	case err != nil:
		a.Log.Printf("host VM: %v", err)
		hostVM.State = "Unknown"
	// A VM this agent is creating is its own before its owner is written.
	case state.Exists && !creating && (ownerID == "" || state.Owner.MachineID != ownerID):
		// Not this pairing's VM: none of its figures are this machine's host VM's.
		foreign = state.Owner
		hostVM.State, hostVM.OwnerMachineID, hostVM.OwnerHostID = status.ForeignVM, foreign.MachineID, foreign.HostID
		if state.Unfinished && foreign.MachineID == "" {
			// Nobody's yet: this machine's agent left it half made.
			hostVM = manifest.HostVM{State: status.UnfinishedVM}
		}
		state = hostvm.State{Exists: true, State: hostVM.State}
	case state.Exists:
		hostVM = manifest.HostVM{
			State: state.State, Heartbeat: state.Heartbeat, GuestReachable: state.GuestReachable, Address: state.Address,
			CPUCores: state.CPUCores, MemoryGB: state.MemoryGB, DiskGB: state.DiskGB,
		}
	}
	if err == nil {
		hostVM.ImageDiskGB = state.ImageDiskGB
	}
	a.Board.SawVM(status.VM{Looked: err == nil, LeftDisk: state.LeftDisk != "", Exists: state.Exists, State: state.State, Heartbeat: state.Heartbeat, GuestReachable: state.GuestReachable})

	report := manifest.Report{
		Status:         manifest.StatusLive,
		Services:       map[string]string{},
		Machine:        manifest.Machine(a.Machine.Read()),
		AgentVersion:   a.Version,
		AgentStartedAt: a.StartedAt.UTC().Format(time.RFC3339),
		HostVM:         &hostVM,
		HardwareID:     a.hardwareID(ctx),
	}
	a.machine.mu.Lock()
	report.Error = a.machine.lastError
	sent := a.machine.lastCommand
	hostVM.LastCommand = sent
	a.machine.mu.Unlock()
	a.putBuild(&report)
	answer, err := a.client.Report(ctx, report)
	if err != nil {
		a.Log.Printf("report: %v", err)
	}
	a.Board.Reported(err, (*status.HostVM)(answer.HostVM))
	if err != nil {
		return
	}
	a.reportTaken()
	a.keepSettings(answer.VMSettings)
	a.machine.mu.Lock()
	if a.machine.lastCommand == sent {
		a.machine.lastCommand = nil
	}
	a.machine.mu.Unlock()
	a.removeSeedOnceEnrolled(ctx, answer.HostVM)
	a.adopt(ctx, foreign, answer.HostVM)
	a.keepSetupProgram(ctx, answer.InstallerSHA256)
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

// adopt takes the VM an earlier pairing of this machine made, once Symphony's answer says its host is this
// machine's now: the VM's notes name this pairing, and the next pass finds its own VM.
func (a *Agent) adopt(ctx context.Context, foreign hostvm.Owner, hostVM *channel.HostVMSummary) {
	if foreign.HostID == "" || hostVM == nil || hostVM.HostID != foreign.HostID || !a.machine.changing.TryLock() {
		return
	}
	defer a.machine.changing.Unlock()
	if err := a.VM.SetOwner(ctx, hostvm.Owner{MachineID: a.machineID(), HostID: foreign.HostID}); err != nil {
		a.Log.Printf("host VM: %v", err)
		return
	}
	a.machine.mu.Lock()
	a.machine.prepared, a.machine.nextPrepare = false, time.Time{}
	a.machine.mu.Unlock()
	a.Board.Record("Kept the host VM through a new pairing", "")
	a.wakeUp()
}

// removeSeedOnceEnrolled notes when Symphony's answer shows the host reported after the VM was
// made (a last report other than the one the first answer after that showed), for the status page,
// and then removes the VM's seed.
func (a *Agent) removeSeedOnceEnrolled(ctx context.Context, hostVM *channel.HostVMSummary) {
	reported := ""
	if hostVM != nil {
		reported = hostVM.LastReportedAt
	}
	a.machine.mu.Lock()
	baseline := a.machine.reportBaseline
	if baseline == nil {
		a.machine.reportBaseline = &reported
	}
	fresh := baseline != nil && reported != "" && reported != *baseline
	if fresh && !a.machine.hostReported {
		a.machine.hostReported = true
		a.Board.SawHostVMReport(true)
	}
	pending := a.machine.seedPending
	a.machine.mu.Unlock()
	if !pending || !fresh {
		return
	}
	// A change in progress (a recreate) makes a new seed: the next pass looks again.
	if !a.machine.changing.TryLock() {
		return
	}
	defer a.machine.changing.Unlock()
	a.machine.mu.Lock()
	still := a.machine.seedPending
	a.machine.mu.Unlock()
	if !still {
		return
	}
	if err := a.VM.RemoveSeed(ctx); err != nil {
		a.Log.Printf("host VM: %v", err)
		a.Board.Record("Could not remove the host VM's seed: "+err.Error(), "")
		return
	}
	a.machine.mu.Lock()
	a.machine.seedPending = false
	a.machine.mu.Unlock()
	a.Board.Record("Removed the host VM's seed", "Its host has enrolled.")
}

// HandleVM takes one command of the machine's stream: vm.restart, vm.recreate or vm.reconfigure
// (with the settings to give the VM), carried out beside the passes, one change at a time, with
// Symphony's reason on the status page; or agent.update (Update), declined while a change of the
// VM is going; or agent.address (MoveAddress). The command is acked when taken; how it ended goes to
// Symphony with the next report. Any other command is refused: a machine takes no run.
func (a *Agent) HandleVM(ctx context.Context, command commands.Command) error {
	var body struct {
		Reason string `json:"reason"`
		StepID string `json:"step_id"`
		channel.Settings
	}
	_ = json.Unmarshal(command.Data, &body)
	if command.Type == commandAgentUpdate {
		return a.Update(ctx, command, a.holdMachineForUpdate, a.machine.changing.Unlock)
	}
	if command.Type == commandAgentAddress {
		return a.MoveAddress(command)
	}
	switch command.Type {
	case "vm.restart", "vm.recreate", "vm.reconfigure":
	default:
		return fmt.Errorf("a machine takes no %s", command.Type)
	}
	a.Board.Record("Symphony asked: "+command.Type, body.Reason)
	received := time.Now()
	a.machine.work.Add(1)
	go func() {
		defer a.machine.work.Done()
		// The pass is woken once the change is over and changing is free: it reports what the
		// change did, and makes a VM it left missing at once when new settings made that due.
		defer a.wakeUp()
		a.machine.changing.Lock()
		defer a.machine.changing.Unlock()
		// A VM made while the recreate waited (the start's replacement) is the new VM it asked for.
		if command.Type == "vm.recreate" && a.madeVMSince(received) {
			a.machine.mu.Lock()
			a.machine.lastCommand = &manifest.HostVMCommand{Type: command.Type, OK: true, StepID: body.StepID}
			a.machine.mu.Unlock()
			a.Board.Record("Left the host VM as it is: it was made after Symphony asked", body.Reason)
			return
		}
		a.changeVM(ctx, command.Type, body.StepID, body.Reason, body.Settings)
	}()
	return nil
}

func (a *Agent) changeVM(ctx context.Context, step, stepID, reason string, settings channel.Settings) {
	var err error
	var done string
	switch step {
	case "vm.restart":
		a.Board.Doing("Restarting VM")
		err, done = a.VM.Restart(ctx), "Restarted the host VM"
	case "vm.reconfigure":
		a.Board.Doing("Applying settings")
		err = a.reconfigure(ctx, settings)
		done = fmt.Sprintf("Applied the host VM's settings: %d cores, %d GB memory, %d GB disk", settings.CPUCores, settings.MemoryGB, settings.DiskGB)
	default:
		a.Board.Doing("Recreating VM")
		done = "Recreated the host VM"
		err = a.recreate(ctx, stepID)
	}
	a.Board.Doing("")
	a.recordOutcome(step, stepID, err)
	if err != nil {
		a.Log.Printf("%s: %v", step, err)
		a.Board.Record(fmt.Sprintf("Could not carry out %s: %v", step, err), reason)
		return
	}
	a.Log.Printf("%s: %s", step, done)
	a.Board.Record(done, reason)
}

// recordOutcome keeps how step ended for the next report. A recreate that failed may have removed
// the VM: the VM is prepared again (created when missing) after PrepareRetry, or after the backoff
// of a creation that failed (countFailedCreation). One that worked made a
// new seed.
func (a *Agent) recordOutcome(step, stepID string, err error) {
	outcome := &manifest.HostVMCommand{Type: step, OK: err == nil, StepID: stepID}
	if err != nil {
		outcome.Error = err.Error()
	}
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	a.machine.lastCommand = outcome
	if step != "vm.recreate" {
		return
	}
	if err != nil {
		a.machine.prepared = false
		a.machine.nextPrepare = time.Time{}
		if wait, _ := a.waitAfterFailure(err); wait > 0 {
			a.machine.nextPrepare = time.Now().Add(wait)
		}
		return
	}
	a.awaitHostReport()
}

// RecreateReadyWithin is how long a recreate tries to have what the new VM needs before it fails, and
// RecreateRetry how far apart it tries.
var (
	RecreateReadyWithin = 2 * time.Minute
	RecreateRetry       = 30 * time.Second
)

// readyToRecreate has what the new VM needs (its image, its network, its enrolment) before the old one
// is removed, so a failure leaves the machine its VM. The enrolment is Symphony's yes to erase the VM, so it
// is asked last, with the step it is for: what came to live on the VM since the command, or a newer step,
// makes it a no, which ends the recreate.
func (a *Agent) readyToRecreate(ctx context.Context, stepID string) (enrolment channel.HostVMEnrolment, err error) {
	// The image takes the time its download takes.
	if err := a.VM.FetchImage(ctx); err != nil {
		return enrolment, err
	}
	ctx, cancel := context.WithTimeout(ctx, RecreateReadyWithin)
	defer cancel()
	for {
		enrolment, tried := a.networkAndEnrolment(ctx, stepID)
		if tried == nil {
			return enrolment, nil
		}
		if kept := channel.KeepsHostVM(tried); kept != "" {
			return enrolment, errors.New(kept)
		}
		if errors.Is(tried, channel.ErrNoYes) {
			return enrolment, channel.ErrNoYes
		}
		// A try the time limit cut short says less than the one before it.
		if err == nil || ctx.Err() == nil {
			err = tried
		}
		a.Log.Printf("vm.recreate: not ready: %v", tried)
		select {
		case <-ctx.Done():
			return enrolment, fmt.Errorf("the host VM is kept, what a new one needs is not there: %w", err)
		case <-time.After(RecreateRetry):
		}
	}
}

func (a *Agent) networkAndEnrolment(ctx context.Context, stepID string) (enrolment channel.HostVMEnrolment, err error) {
	if err := a.VM.EnsureNetwork(ctx); err != nil {
		return enrolment, err
	}
	if enrolment, err = a.client.HostVMEnrolment(ctx, a.VM.GuestPlatform(), channel.Making{What: channel.MakingAgain, StepID: stepID}); err != nil {
		return enrolment, fmt.Errorf("the host VM's enrolment: %w", err)
	}
	return enrolment, nil
}

// recreate erases the VM and makes it again, as step stepID of Symphony's says: the one place that erases a
// VM whose making ended.
func (a *Agent) recreate(ctx context.Context, stepID string) error {
	if stepID == "" {
		return channel.ErrNoYes
	}
	settings, err := a.currentSettings()
	if err != nil {
		return err
	}
	enrolment, err := a.readyToRecreate(ctx, stepID)
	if err != nil {
		return err
	}
	defer a.markCreating()()
	if err := a.VM.Recreate(ctx, enrolment.UserData, settings, hostvm.Owner{MachineID: a.machineID(), HostID: enrolment.HostID}); err != nil {
		return &creationError{err, settings}
	}
	a.madeVM()
	return nil
}

// reconfigure gives the VM settings (stopped, changed, started again) and keeps them as its own. A
// VM not made yet takes them when it is made.
func (a *Agent) reconfigure(ctx context.Context, settings channel.Settings) error {
	state, err := a.VM.Inspect(ctx)
	if err != nil {
		return err
	}
	// A VM that has the settings already (the command sent again after a restart) is left running.
	if state.Exists && state.Settings() != hostvm.Settings(settings) {
		if err := a.VM.Reconfigure(ctx, hostvm.Settings(settings)); err != nil {
			return err
		}
	}
	a.machine.mu.Lock()
	// The VM made due is made by the pass HandleVM wakes once the change lock is free.
	a.retryCreationOnNewSettings(&settings)
	kept := channel.VMSettings{}
	if a.machine.settings != nil {
		kept = *a.machine.settings
	}
	kept.Current = &settings
	a.machine.settings = &kept
	a.machine.mu.Unlock()
	if a.Board != nil {
		a.Board.SawSettings(&kept)
	}
	return nil
}
