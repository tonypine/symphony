package agent

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/hostvm"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/status"
)

// machineVM is one VM of the machine: its driver, and what the agent keeps of it between passes. Nothing here is
// another VM's, so a change of one never waits for, or touches, another. The machine's mu guards every field but
// changing.
type machineVM struct {
	agent  *Agent
	name   string
	driver hostvm.VM

	// changing is held while the VM is prepared, restarted, stopped, started, reconfigured or recreated: one change
	// of it at a time.
	changing sync.Mutex

	// hostID is the VM's host in Symphony: the one the VM was made for when it is this machine's (owned), else the one
	// Symphony last gave its name; empty while neither is known.
	hostID string
	owned  bool

	prepared    bool
	nextPrepare time.Time
	lastError   string
	// lookError is why the last look at the VM could not tell its state; empty when it could.
	lookError string
	// lastCommand is how the last command Symphony sent for the VM ended, until a report has carried it.
	lastCommand *manifest.HostVMCommand
	// earlierFailures are the commands for the VM that failed and that a later one came after before a report carried
	// them, oldest first, until a report has carried each: a failure is never lost to the command after it.
	earlierFailures []*manifest.HostVMCommand
	// lastCommandDone is closed once the last command received for the VM was carried out: the next waits for it, so
	// they are carried out in the order they came (changing alone does not keep it). Nil before the first.
	lastCommandDone chan struct{}
	// seedPending: the VM may still hold its cloud-init seed, removed once its host has reported
	// after it was made (hostReported). reportBaseline is the host's last report Symphony answered
	// first after that; nil until an answer is read.
	seedPending    bool
	reportBaseline *string
	hostReported   bool
	// madeAt is when this agent last made the VM (created or replaced it); zero before it did.
	madeAt time.Time
	// stoppedAt is when this agent last stopped the VM for a person; zero before it did.
	stoppedAt time.Time
	// creating is set while this agent creates (or recreates) the VM: until the creation ends, a
	// Mac's VM has no owner file yet and is this machine's all the same.
	creating bool
	// failedCreations is how many creations of the VM (a create or a recreate) failed in a row since
	// the last that worked.
	failedCreations int
	// settings is what Symphony last said of the VM's settings: at pairing, in a report's answer, in the answer to a
	// change, with vm.create; nil before it has said anything.
	settings *channel.VMSettings
	// deletions counts the deletions of the VM that are going or wait their turn; cancelChange ends the change of it that is
	// going (interrupt), nil before the first.
	deletions    int
	cancelChange context.CancelFunc
}

// isFirst is whether the VM is the machine's first, whose state the status page, the tray and the installer's window
// tell step by step.
func (v *machineVM) isFirst() bool { return v.name == hostvm.FirstName }

// label is text about the VM, led by its name when it is not the machine's first.
func (v *machineVM) label(text string) string {
	if v.isFirst() {
		return text
	}
	return v.name + ": " + text
}

func (v *machineVM) logf(format string, args ...any) {
	v.agent.Log.Print(v.label(fmt.Sprintf(format, args...)))
}

func (v *machineVM) record(text, reason string) { v.agent.Board.Record(v.label(text), reason) }

// doing puts what the agent does to the VM now on the board; empty when it is done.
func (v *machineVM) doing(what string) {
	if v.isFirst() {
		v.agent.Board.Doing(what)
		return
	}
	v.agent.Board.DoingToOther(v.name, what)
}

// keepSettings keeps what Symphony said of the host VM's settings, for the setup page, the status
// page and the VM's creation. Chosen settings that change while the VM is not made (the first ones,
// or new ones after creations failed) have it made at once.
func (v *machineVM) keepSettings(settings *channel.VMSettings) {
	if settings == nil {
		return
	}
	v.agent.machine.mu.Lock()
	retry := v.retryCreationOnNewSettings(settings.Current)
	v.settings = settings
	v.agent.machine.mu.Unlock()
	if v.agent.Board != nil && v.isFirst() {
		v.agent.Board.SawSettings(settings)
	}
	if retry {
		v.agent.WakeUp()
	}
}

// retryCreationOnNewSettings answers whether next, the settings Symphony says the VM has, are new
// while the VM is not prepared: then the creation is due at once, its backoff forgotten, since the
// settings may be what failed it (a disk too large for the machine). The caller holds machine.mu
// and wakes the agent when it answers true (HandleVM does, for a vm.reconfigure).
func (v *machineVM) retryCreationOnNewSettings(next *channel.Settings) bool {
	if next == nil || v.prepared {
		return false
	}
	if kept := v.settings; kept != nil && kept.Current != nil && *kept.Current == *next {
		return false
	}
	v.nextPrepare, v.failedCreations = time.Time{}, 0
	return true
}

// currentSettings are the settings the host VM has (or is made with).
func (v *machineVM) currentSettings() (hostvm.Settings, error) {
	v.agent.machine.mu.Lock()
	defer v.agent.machine.mu.Unlock()
	if v.settings == nil || v.settings.Current == nil {
		return hostvm.Settings{}, errNoSettingsYet
	}
	return hostvm.Settings(*v.settings.Current), nil
}

// prepare locks down the VM's folder, asserts the VM's network, creates the VM when there is none
// (with a fresh enrolment of its host from Symphony), replaces one whose making never ended the same way,
// when Symphony agrees that nothing lives on it, and asserts the auto start of the VM made for this
// machine. Any other VM or disk is kept: what it holds is not known here, and one a person stopped stays stopped. The caller
// holds changing. A failure is reported, answered, and tried again after PrepareRetry; a failed creation after its
// backoff (countFailedCreation).
func (v *machineVM) prepare(ctx context.Context) error {
	err := v.makeOrKeep(ctx)
	if v.isDeleted() {
		// Asked before or while it was prepared: whatever that came to, nothing more is made of it.
		err = errDeletedVM
	}
	v.agent.machine.mu.Lock()
	defer v.agent.machine.mu.Unlock()
	v.prepared = err == nil
	if errors.Is(err, errDeletedVM) {
		v.lastError = ""
		v.sawError("")
		return err
	}
	if errors.Is(err, errNoSettingsYet) {
		// Prepared again at the next pass, or at once when the settings are chosen.
		v.nextPrepare, v.lastError = time.Time{}, ""
		v.sawError("")
		return err
	}
	if err != nil {
		wait, counted := v.waitAfterFailure(err)
		switch {
		case counted:
			err = fmt.Errorf("%w (try %d in a row that failed; next try in %s)", err, v.failedCreations, wait)
			v.nextPrepare = time.Now().Add(wait)
		case wait == 0:
			err = fmt.Errorf("%w (the settings changed meanwhile; next try now, with them)", err)
			v.nextPrepare = time.Time{}
		default:
			v.nextPrepare = time.Now().Add(wait)
		}
		v.lastError = err.Error()
		v.sawError(err.Error())
		v.logf("host VM: %v; again in %s", err, wait)
		v.record("Could not prepare the host VM: "+err.Error(), "")
		return err
	}
	v.lastError = ""
	v.sawError("")
	// A VM made before this start is waited for as one made now: its report, then its seed's removal.
	v.awaitHostReport()
	return nil
}

// sawError puts why the VM could not be prepared on the installer's window, which shows the first VM's making.
func (v *machineVM) sawError(text string) {
	if v.isFirst() {
		v.agent.Board.SawVMError(text)
	}
}

func (v *machineVM) sawHostReport(reported bool) {
	if v.isFirst() {
		v.agent.Board.SawHostVMReport(reported)
	}
}

// awaitHostReport waits for the host to report after now: until then the host VM has not reported
// since it was made, and then its seed is removed. The caller holds machine.mu.
func (v *machineVM) awaitHostReport() {
	v.seedPending, v.reportBaseline, v.hostReported = true, nil, false
	v.sawHostReport(false)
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
func (v *machineVM) waitAfterFailure(err error) (time.Duration, bool) {
	var failed *creationError
	if !errors.As(err, &failed) {
		return PrepareRetry, false
	}
	if kept := v.settings; kept != nil && kept.Current != nil && hostvm.Settings(*kept.Current) != failed.settings {
		return 0, false
	}
	return v.countFailedCreation(), true
}

// countFailedCreation counts one more creation failed in a row and answers the wait before the
// next: PrepareRetry, doubled for each earlier failure in the row, at most MaxCreationRetry. The
// caller holds machine.mu.
func (v *machineVM) countFailedCreation() time.Duration {
	v.failedCreations++
	wait := PrepareRetry
	for range v.failedCreations - 1 {
		if wait >= MaxCreationRetry/2 {
			return MaxCreationRetry
		}
		wait *= 2
	}
	return min(wait, MaxCreationRetry)
}

// errMadeByHand refuses a change of a VM no agent made, which has the name of one Symphony knows.
var errMadeByHand = errors.New("the VM of that name on this machine was not made by Symphony, so it is left alone")

// isMadeByHand is whether the VM is there, beside the machine's first, and no agent made it: it names no owner, and no
// making of it was begun.
func (v *machineVM) isMadeByHand(ctx context.Context) bool {
	if v.isFirst() {
		return false
	}
	state, err := v.driver.Inspect(ctx)
	return err == nil && state.Exists && !state.Unfinished && state.Owner == (hostvm.Owner{})
}

// errStopped refuses a change of a VM a person stopped.
var errStopped = errors.New("the host VM is stopped: start it first")

// errAnotherPairingsVM: Symphony gives the VM to this machine when it knows its host (adopt); else only a
// person knows whether it may go.
var errAnotherPairingsVM = errors.New("the host VM on this machine was not made for this pairing and may hold an environment's data, so it is kept: Recreate… beside this machine in Symphony's settings erases it and makes a new one")

func (v *machineVM) makeOrKeep(ctx context.Context) error {
	if err := v.refuseDeleted(); err != nil {
		return err
	}
	machineID := v.agent.machineID()
	if machineID == "" {
		return errNoMachineID
	}
	if err := v.driver.LockDown(ctx); err != nil {
		return err
	}
	if err := v.driver.EnsureNetwork(ctx); err != nil {
		return err
	}
	state, err := v.driver.Inspect(ctx)
	if err != nil {
		return err
	}
	if state.Exists && state.Owner.MachineID != "" {
		return v.keepWholeVM(ctx, state, machineID)
	}
	if state.Stopped {
		// A stopped VM that is gone is not made again before a person starts it.
		return nil
	}
	return v.make(ctx, state, machineID)
}

// make creates the VM where there is none, or makes over one whose making never ended, with Symphony's enrolment.
func (v *machineVM) make(ctx context.Context, state hostvm.State, machineID string) error {
	switch {
	case state.Unfinished:
	case state.Exists:
		return errAnotherPairingsVM
	case state.LeftDisk != "":
		return &hostvm.ErrKept{What: "a host VM's disk, " + state.LeftDisk + ","}
	}
	settings, err := v.currentSettings()
	if err != nil {
		return err
	}
	if state.Exists {
		v.doing("Replacing VM")
	} else {
		v.doing("Creating VM")
	}
	defer v.doing("")
	if err := v.driver.FetchImage(ctx); err != nil {
		return err
	}
	if v.isFirst() {
		v.agent.Board.AtVMStage(hostvm.StagePrepare, 0, 0)
	}
	making := channel.Making{What: channel.MakingNew}
	if state.Exists || state.LeftDisk != "" {
		making.What = channel.MakingOver
	}
	enrolment, err := v.agent.client.HostVMEnrolment(ctx, v.driver.GuestPlatform(), v.named(making))
	if err != nil {
		return fmt.Errorf("the host VM's enrolment: %w", err)
	}
	owner := hostvm.Owner{MachineID: machineID, HostID: enrolment.HostID}
	defer v.markCreating()()
	if !state.Exists {
		if err := v.driver.Create(ctx, enrolment.Provisioning(), settings, owner); err != nil {
			return &creationError{err, settings}
		}
		v.madeVM(enrolment.HostID)
		v.logf("created the host VM for host %s", enrolment.HostID)
		v.record("Created the host VM", "")
		return nil
	}
	if err := v.driver.Recreate(ctx, enrolment.Provisioning(), settings, owner); err != nil {
		return &creationError{err, settings}
	}
	v.madeVM(enrolment.HostID)
	v.logf("replaced a host VM that was never finished with one for host %s", enrolment.HostID)
	v.record("Replaced the host VM", "It was never finished.")
	return nil
}

// named is making with the VM it is about, so Symphony's yes to erase is for this one.
func (v *machineVM) named(making channel.Making) channel.Making {
	v.agent.machine.mu.Lock()
	defer v.agent.machine.mu.Unlock()
	making.HostID, making.Name = v.hostID, v.name
	return making
}

// keepWholeVM prepares a VM that names its owner: it is whole, whatever its making left noted (an erasing that
// was cut short before it removed the VM notes it too), so it is never made over. This machine's starts with it,
// and runs again if the erasing stopped it; one a person stopped is left as it is.
func (v *machineVM) keepWholeVM(ctx context.Context, state hostvm.State, machineID string) error {
	if state.Unfinished {
		if err := v.driver.Finished(); err != nil {
			return err
		}
	}
	if state.Owner.MachineID != machineID {
		return errAnotherPairingsVM
	}
	if state.Stopped {
		if state.State != "Running" {
			return nil
		}
		// Someone started it on the machine itself: it is not stopped any more.
		return v.driver.Start(ctx)
	}
	if err := v.driver.EnsureAutoStart(ctx); err != nil {
		return err
	}
	if state.Unfinished && state.State != "Running" {
		return v.driver.Restart(ctx)
	}
	return nil
}

// prepareBeside prepares the VM (prepare) beside the passes, which go on reporting, and wakes
// them once it is done, so the next report says how it went. The caller holds changing,
// which it hands over: it is released when the preparation ends. The agent's stop waits for it.
func (v *machineVM) prepareBeside(ctx context.Context) {
	v.agent.machine.work.Add(1)
	ctx, done := v.interruptible(ctx)
	go func() {
		defer v.agent.machine.work.Done()
		_ = v.prepare(ctx)
		done()
		v.changing.Unlock()
		v.agent.WakeUp()
	}()
}

// isCreating is whether this agent is creating the VM now.
func (v *machineVM) isCreating() bool {
	v.agent.machine.mu.Lock()
	defer v.agent.machine.mu.Unlock()
	return v.creating
}

// markCreating marks the VM as being created by this agent, until the function it answers is called.
func (v *machineVM) markCreating() (done func()) {
	v.agent.machine.mu.Lock()
	v.creating = true
	v.agent.machine.mu.Unlock()
	return func() {
		v.agent.machine.mu.Lock()
		v.creating = false
		v.agent.machine.mu.Unlock()
	}
}

// madeVM records that the VM was made (created or replaced) for host hostID now: no creation failed since.
func (v *machineVM) madeVM(hostID string) {
	v.agent.machine.mu.Lock()
	defer v.agent.machine.mu.Unlock()
	v.madeAt = time.Now()
	v.failedCreations = 0
	v.hostID, v.owned = hostID, true
}

// takeTurn places a command received now after those received before it: it waits on before, and closes done once it
// was carried out.
func (v *machineVM) takeTurn() (before <-chan struct{}, done chan struct{}) {
	v.agent.machine.mu.Lock()
	defer v.agent.machine.mu.Unlock()
	before, done = v.lastCommandDone, make(chan struct{})
	v.lastCommandDone = done
	return before, done
}

// stoppedVMSince is whether a person's stop of the VM was carried out after since.
func (v *machineVM) stoppedVMSince(since time.Time) bool {
	v.agent.machine.mu.Lock()
	defer v.agent.machine.mu.Unlock()
	return v.stoppedAt.After(since)
}

// madeVMSince is whether the VM was made after since.
func (v *machineVM) madeVMSince(since time.Time) bool {
	v.agent.machine.mu.Lock()
	defer v.agent.machine.mu.Unlock()
	return v.madeAt.After(since)
}

// look is what the hypervisor says of the VM, as the report tells it, and the owner of one that is another pairing's.
func (v *machineVM) look(ctx context.Context) (hostVM manifest.HostVM, foreign hostvm.Owner) {
	hostVM.State = "Missing"
	// A creation may end while the VM is inspected: one that ran before or after it still owns the
	// VM that Inspect saw without an owner.
	creating := v.isCreating()
	state, err := v.driver.Inspect(ctx)
	if err != nil && errors.Is(ctx.Err(), context.DeadlineExceeded) {
		err = fmt.Errorf("the hypervisor gave no answer in %s: %w", v.agent.answerWithin(), err)
	}
	creating = v.isCreating() || creating
	machineID := v.agent.machineID()
	switch {
	case err != nil:
		v.logf("host VM: %v", err)
		hostVM.State = "Unknown"
	// A VM this agent is creating is its own before its owner is written.
	case state.Exists && !creating && (machineID == "" || state.Owner.MachineID != machineID):
		// Not this pairing's VM: none of its figures are this machine's host VM's.
		foreign = state.Owner
		hostVM.State, hostVM.OwnerMachineID, hostVM.OwnerHostID = status.ForeignVM, foreign.MachineID, foreign.HostID
		if state.Unfinished && foreign.MachineID == "" {
			// Nobody's yet: this machine's agent left it half made.
			hostVM = manifest.HostVM{State: status.UnfinishedVM}
		}
		state = hostvm.State{Exists: true, State: hostVM.State, ImageDiskGB: state.ImageDiskGB}
	case state.Exists:
		hostVM = manifest.HostVM{
			State: state.State, Heartbeat: state.Heartbeat, GuestReachable: state.GuestReachable, Address: state.Address,
			CPUCores: state.CPUCores, MemoryGB: state.MemoryGB, DiskGB: state.DiskGB, Stopped: state.Stopped && state.State != "Running",
		}
		v.sawOwner(state)
	}
	hostVM.Name, hostVM.Making = v.name, creating
	if err == nil {
		hostVM.ImageDiskGB = state.ImageDiskGB
	}
	v.agent.machine.mu.Lock()
	v.lookError = ""
	if err != nil {
		v.lookError = err.Error()
	}
	if v.owned && foreign == (hostvm.Owner{}) {
		hostVM.HostID = v.hostID
	}
	hostVM.Deleting = v.deletions > 0
	hostVM.LastCommand = v.lastCommand
	hostVM.EarlierFailures = slices.Clone(v.earlierFailures)
	v.agent.machine.mu.Unlock()
	v.sawVM(status.VM{Looked: err == nil, LeftDisk: state.LeftDisk != "", Exists: state.Exists, State: state.State, Heartbeat: state.Heartbeat, GuestReachable: state.GuestReachable})
	return hostVM, foreign
}

// sawOwner keeps the host the VM was made for, when that was for this machine, and has one a person stopped here and
// someone started on the machine itself prepared again: it is not stopped any more.
func (v *machineVM) sawOwner(state hostvm.State) {
	v.agent.machine.mu.Lock()
	defer v.agent.machine.mu.Unlock()
	if state.Owner.HostID != "" && state.Owner.MachineID == v.agent.hostID {
		v.hostID, v.owned = state.Owner.HostID, true
	}
	if state.Stopped && state.State == "Running" {
		v.prepared, v.nextPrepare = false, time.Time{}
	}
}

func (v *machineVM) sawVM(vm status.VM) {
	if v.isFirst() {
		v.agent.Board.SawVM(vm)
		return
	}
	v.agent.Board.SawOtherVM(v.name, vm)
}

// heard takes what Symphony answered of the VM to a report that carried sent of it: its host, its settings, whether its
// host has reported, and whose it is.
func (v *machineVM) heard(ctx context.Context, sent manifest.HostVM, foreign hostvm.Owner, summary *channel.HostVMSummary, settings *channel.VMSettings) {
	v.keepSettings(settings)
	v.agent.machine.mu.Lock()
	if v.lastCommand == sent.LastCommand {
		v.lastCommand = nil
	}
	v.earlierFailures = slices.DeleteFunc(v.earlierFailures, func(failure *manifest.HostVMCommand) bool {
		return slices.Contains(sent.EarlierFailures, failure)
	})
	if !v.owned && summary != nil {
		v.hostID = summary.HostID
	}
	v.agent.machine.mu.Unlock()
	v.removeSeedOnceEnrolled(ctx, summary)
	v.adopt(ctx, foreign, summary)
}

// adopt takes the VM an earlier pairing of this machine made, once Symphony's answer says its host is this
// machine's now: the VM's notes name this pairing, and the next pass finds its own VM.
func (v *machineVM) adopt(ctx context.Context, foreign hostvm.Owner, hostVM *channel.HostVMSummary) {
	if foreign.HostID == "" || hostVM == nil || hostVM.HostID != foreign.HostID || !v.changing.TryLock() {
		return
	}
	defer v.changing.Unlock()
	if err := v.driver.SetOwner(ctx, hostvm.Owner{MachineID: v.agent.machineID(), HostID: foreign.HostID}); err != nil {
		v.logf("host VM: %v", err)
		return
	}
	v.agent.machine.mu.Lock()
	v.prepared, v.nextPrepare = false, time.Time{}
	v.agent.machine.mu.Unlock()
	v.record("Kept the host VM through a new pairing", "")
	v.agent.WakeUp()
}

// removeSeedOnceEnrolled notes when Symphony's answer shows the host reported after the VM was
// made (a last report other than the one the first answer after that showed), for the status page,
// and then removes the VM's seed.
func (v *machineVM) removeSeedOnceEnrolled(ctx context.Context, hostVM *channel.HostVMSummary) {
	reported := ""
	if hostVM != nil {
		reported = hostVM.LastReportedAt
	}
	v.agent.machine.mu.Lock()
	baseline := v.reportBaseline
	if baseline == nil {
		v.reportBaseline = &reported
	}
	fresh := baseline != nil && reported != "" && reported != *baseline
	if fresh && !v.hostReported {
		v.hostReported = true
		v.sawHostReport(true)
	}
	pending := v.seedPending
	v.agent.machine.mu.Unlock()
	if !pending || !fresh {
		return
	}
	// A change in progress (a recreate) makes a new seed: the next pass looks again.
	if !v.changing.TryLock() {
		return
	}
	defer v.changing.Unlock()
	v.agent.machine.mu.Lock()
	still := v.seedPending
	v.agent.machine.mu.Unlock()
	if !still {
		return
	}
	if err := v.driver.RemoveSeed(ctx); err != nil {
		v.logf("host VM: %v", err)
		v.record("Could not remove the host VM's seed: "+err.Error(), "")
		return
	}
	v.agent.machine.mu.Lock()
	v.seedPending = false
	v.agent.machine.mu.Unlock()
	v.record("Removed the host VM's seed", "Its host has enrolled.")
}

func (v *machineVM) change(ctx context.Context, step, stepID, reason string, settings channel.Settings) {
	ctx, ended := v.interruptible(ctx)
	defer ended()
	err := v.refuseDeleted()
	var done string
	switch {
	case err != nil:
	case v.isMadeByHand(ctx):
		err = errMadeByHand
	case step == "vm.restart":
		v.doing("Restarting VM")
		err, done = v.restart(ctx), "Restarted the host VM"
	case step == "vm.stop":
		v.doing("Stopping VM")
		err, done = v.stop(ctx), "Stopped the host VM"
		if err == nil {
			v.agent.machine.mu.Lock()
			v.stoppedAt = time.Now()
			v.agent.machine.mu.Unlock()
		}
	case step == "vm.start":
		v.doing("Starting VM")
		err, done = v.start(ctx), "Started the host VM"
	case step == "vm.create":
		err, done = v.prepare(ctx), "Made the host VM"
	case step == "vm.reconfigure":
		v.doing("Applying settings")
		err = v.reconfigure(ctx, settings)
		done = fmt.Sprintf("Applied the host VM's settings: %d cores, %d GB memory, %d GB disk", settings.CPUCores, settings.MemoryGB, settings.DiskGB)
	default:
		v.doing("Recreating VM")
		done = "Recreated the host VM"
		err = v.recreate(ctx, stepID)
	}
	v.doing("")
	v.recordOutcome(step, stepID, err)
	if err != nil {
		v.logf("%s: %v", step, err)
		v.record(fmt.Sprintf("Could not carry out %s: %v", step, err), reason)
		return
	}
	v.logf("%s: %s", step, done)
	v.record(done, reason)
}

// maxEarlierFailures is how many failures a later command came after wait for a report at most.
const maxEarlierFailures = 16

// recordOutcome keeps how step ended for the next report; a failure it comes after waits beside it (earlierFailures). A recreate that failed may have removed
// the VM: the VM is prepared again (created when missing) after PrepareRetry, or after the backoff
// of a creation that failed (countFailedCreation). One that worked made a
// new seed.
func (v *machineVM) recordOutcome(step, stepID string, err error) {
	outcome := &manifest.HostVMCommand{Type: step, OK: err == nil, StepID: stepID}
	if err != nil {
		outcome.Error = err.Error()
	}
	v.agent.machine.mu.Lock()
	defer v.agent.machine.mu.Unlock()
	if v.lastCommand != nil && !v.lastCommand.OK {
		// Bounded: the oldest go first while Symphony takes no report.
		v.earlierFailures = append(v.earlierFailures[max(0, len(v.earlierFailures)-maxEarlierFailures+1):], v.lastCommand)
	}
	v.lastCommand = outcome
	if step != "vm.recreate" {
		return
	}
	if err != nil {
		v.prepared = false
		v.nextPrepare = time.Time{}
		if wait, _ := v.waitAfterFailure(err); wait > 0 {
			v.nextPrepare = time.Now().Add(wait)
		}
		return
	}
	v.awaitHostReport()
}

// restart shuts the VM down and starts it. One a person stopped is started: Symphony asks a restart of none it holds
// stopped (a restart taken before a stop it carried out after is refused before it gets here).
func (v *machineVM) restart(ctx context.Context) error {
	if state, err := v.driver.Inspect(ctx); err == nil && state.Stopped {
		return v.driver.Start(ctx)
	}
	return v.driver.Restart(ctx)
}

// stop shuts the VM down, to stay so until start. One that is stopped already (the command sent again after a restart)
// is left as it is.
func (v *machineVM) stop(ctx context.Context) error {
	state, err := v.driver.Inspect(ctx)
	switch {
	case err != nil:
		return err
	case !state.Exists:
		return errors.New("there is no host VM to stop")
	case state.Stopped && state.State != "Running":
		return nil
	}
	return v.driver.Stop(ctx)
}

// start ends a stop: it starts the VM, and makes one that is gone. One that runs is left running.
func (v *machineVM) start(ctx context.Context) error {
	state, err := v.driver.Inspect(ctx)
	switch {
	case err != nil:
		return err
	case !state.Exists:
		return v.make(ctx, state, v.agent.machineID())
	case !state.Stopped && state.State == "Running":
		return nil
	}
	return v.driver.Start(ctx)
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
func (v *machineVM) readyToRecreate(ctx context.Context, stepID string) (enrolment channel.HostVMEnrolment, err error) {
	// The image takes the time its download takes.
	if err := v.driver.FetchImage(ctx); err != nil {
		return enrolment, err
	}
	ctx, cancel := context.WithTimeout(ctx, RecreateReadyWithin)
	defer cancel()
	for {
		enrolment, tried := v.networkAndEnrolment(ctx, stepID)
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
		v.logf("vm.recreate: not ready: %v", tried)
		select {
		case <-ctx.Done():
			return enrolment, fmt.Errorf("the host VM is kept, what a new one needs is not there: %w", err)
		case <-time.After(RecreateRetry):
		}
	}
}

func (v *machineVM) networkAndEnrolment(ctx context.Context, stepID string) (enrolment channel.HostVMEnrolment, err error) {
	if err := v.driver.EnsureNetwork(ctx); err != nil {
		return enrolment, err
	}
	if enrolment, err = v.agent.client.HostVMEnrolment(ctx, v.driver.GuestPlatform(), v.named(channel.Making{What: channel.MakingAgain, StepID: stepID})); err != nil {
		return enrolment, fmt.Errorf("the host VM's enrolment: %w", err)
	}
	return enrolment, nil
}

// recreate erases the VM and makes it again, as step stepID of Symphony's says: the one place that erases a
// VM whose making ended.
func (v *machineVM) recreate(ctx context.Context, stepID string) error {
	if stepID == "" {
		return channel.ErrNoYes
	}
	if state, err := v.driver.Inspect(ctx); err == nil && state.Stopped {
		return errStopped
	}
	settings, err := v.currentSettings()
	if err != nil {
		return err
	}
	enrolment, err := v.readyToRecreate(ctx, stepID)
	if err != nil {
		return err
	}
	defer v.markCreating()()
	if err := v.driver.Recreate(ctx, enrolment.Provisioning(), settings, hostvm.Owner{MachineID: v.agent.machineID(), HostID: enrolment.HostID}); err != nil {
		return &creationError{err, settings}
	}
	v.madeVM(enrolment.HostID)
	return nil
}

// reconfigure gives the VM settings (stopped, changed, started again) and keeps them as its own. A
// VM not made yet takes them when it is made.
func (v *machineVM) reconfigure(ctx context.Context, settings channel.Settings) error {
	state, err := v.driver.Inspect(ctx)
	if err != nil {
		return err
	}
	if state.Stopped {
		return errStopped
	}
	// A VM that has the settings already (the command sent again after a restart) is left running.
	if state.Exists && state.Settings() != hostvm.Settings(settings) {
		if err := v.driver.Reconfigure(ctx, hostvm.Settings(settings)); err != nil {
			return err
		}
	}
	v.agent.machine.mu.Lock()
	// The VM made due is made by the pass HandleVM wakes once the change lock is free.
	v.retryCreationOnNewSettings(&settings)
	kept := channel.VMSettings{}
	if v.settings != nil {
		kept = *v.settings
	}
	kept.Current = &settings
	v.settings = &kept
	v.agent.machine.mu.Unlock()
	if v.agent.Board != nil && v.isFirst() {
		v.agent.Board.SawSettings(&kept)
	}
	return nil
}
