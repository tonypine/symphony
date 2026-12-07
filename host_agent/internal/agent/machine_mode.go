package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/hyperv"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/status"
)

// VM is the host VM a machine's agent owns: hyperv.VM on a Windows machine.
type VM interface {
	LockDown(ctx context.Context) error
	EnsureNetwork(ctx context.Context) error
	EnsureAutoStart(ctx context.Context) error
	Inspect(ctx context.Context) (hyperv.State, error)
	Create(ctx context.Context, userData string) error
	Restart(ctx context.Context) error
	Recreate(ctx context.Context, userData string) error
	RemoveSeed(ctx context.Context) error
}

// PrepareRetry is the wait before a VM that could not be prepared (its network, its creation) is
// tried again.
var PrepareRetry = 5 * time.Minute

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
	// after it was made. seedBaseline is the host's last report Symphony answered first after
	// that; nil until an answer is read.
	seedPending  bool
	seedBaseline *string
}

// RunMachine is a machine's agent: it enrols as a machine, prepares the host VM (its folder's
// access, its switch and NAT, the VM itself when there is none, its auto start: all asserted again
// at every start), then
// reports the VM's state every Interval and restarts or recreates it when Symphony says so
// (vm.restart, vm.recreate on the command stream). It decides no recovery itself.
func (a *Agent) RunMachine(ctx context.Context) error {
	if a.Kind == "" {
		a.Kind = machineKind
	}
	if a.Board == nil {
		a.Board = status.NewBoard(a.Version)
	}
	if err := a.Start(ctx); err != nil {
		return err
	}
	a.Board.Record("Agent started", "")
	var stream sync.WaitGroup
	stream.Add(1)
	go func() {
		defer stream.Done()
		_ = a.commandStream.Run(ctx, func(command commands.Command) error { return a.HandleVM(ctx, command) })
	}()
	defer stream.Wait()
	defer a.machine.work.Wait()
	a.machine.changing.Lock()
	a.PrepareVM(ctx)
	a.machine.changing.Unlock()
	for {
		a.MachinePass(ctx)
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(a.Interval):
		}
	}
}

// PrepareVM locks down the VM's folder, asserts the VM's network, creates the VM when there is none
// (with a fresh enrolment of its host from Symphony) and asserts its auto start. The caller holds
// machine.changing. A failure is reported and tried again after PrepareRetry.
func (a *Agent) PrepareVM(ctx context.Context) {
	err := a.prepareVM(ctx)
	a.machine.mu.Lock()
	defer a.machine.mu.Unlock()
	a.machine.prepared = err == nil
	if err != nil {
		a.machine.nextPrepare = time.Now().Add(PrepareRetry)
		a.machine.lastError = err.Error()
		a.Log.Printf("host VM: %v; again in %s", err, PrepareRetry)
		a.Board.Record("Could not prepare the host VM: "+err.Error(), "")
		return
	}
	a.machine.lastError = ""
	// A seed left by a VM made before this start is removed as one made now.
	a.awaitSeedRemoval()
}

// awaitSeedRemoval has the seed removed once the host reports after now. The caller holds
// machine.mu.
func (a *Agent) awaitSeedRemoval() {
	a.machine.seedPending, a.machine.seedBaseline = true, nil
}

func (a *Agent) prepareVM(ctx context.Context) error {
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
	if state.Exists {
		return a.VM.EnsureAutoStart(ctx)
	}
	a.Board.Doing("Creating VM")
	defer a.Board.Doing("")
	enrolment, err := a.client.HostVMEnrolment(ctx)
	if err != nil {
		return fmt.Errorf("the host VM's enrolment: %w", err)
	}
	if err := a.VM.Create(ctx, enrolment.UserData); err != nil {
		return err
	}
	a.Log.Printf("created the host VM for host %s", enrolment.HostID)
	a.Board.Record("Created the host VM", "")
	return nil
}

// MachinePass prepares the VM again when it is due, then reports the machine and its VM's state,
// and keeps what Symphony answers for the status page and the tray.
func (a *Agent) MachinePass(ctx context.Context) {
	a.machine.mu.Lock()
	due := !a.machine.prepared && !time.Now().Before(a.machine.nextPrepare)
	a.machine.mu.Unlock()
	// A change in progress (a recreate) is not waited for: the pass reports meanwhile.
	if due && a.machine.changing.TryLock() {
		a.PrepareVM(ctx)
		a.machine.changing.Unlock()
	}

	hostVM := manifest.HostVM{State: "Missing"}
	state, err := a.VM.Inspect(ctx)
	switch {
	case err != nil:
		a.Log.Printf("host VM: %v", err)
		hostVM.State = "Unknown"
	case state.Exists:
		hostVM = manifest.HostVM{State: state.State, Heartbeat: state.Heartbeat, GuestReachable: state.GuestReachable, Address: hyperv.GuestAddress}
	}
	a.Board.SawVM(status.VM(state))

	report := manifest.Report{
		Status:         manifest.StatusLive,
		Services:       map[string]string{},
		Machine:        manifest.Machine(a.Machine.Read()),
		AgentVersion:   a.Version,
		AgentStartedAt: a.StartedAt.UTC().Format(time.RFC3339),
		HostVM:         &hostVM,
	}
	a.machine.mu.Lock()
	report.Error = a.machine.lastError
	sent := a.machine.lastCommand
	hostVM.LastCommand = sent
	a.machine.mu.Unlock()
	answer, err := a.client.Report(ctx, report)
	if err != nil {
		a.Log.Printf("report: %v", err)
	}
	a.Board.Reported(err, (*status.HostVM)(answer.HostVM))
	if err != nil {
		return
	}
	a.machine.mu.Lock()
	if a.machine.lastCommand == sent {
		a.machine.lastCommand = nil
	}
	a.machine.mu.Unlock()
	a.removeSeedOnceEnrolled(ctx, answer.HostVM)
}

// removeSeedOnceEnrolled removes the VM's seed once Symphony's answer shows its host reported after
// the VM was made: a last report other than the one the first answer after that showed.
func (a *Agent) removeSeedOnceEnrolled(ctx context.Context, hostVM *channel.HostVMSummary) {
	reported := ""
	if hostVM != nil {
		reported = hostVM.LastReportedAt
	}
	a.machine.mu.Lock()
	pending, baseline := a.machine.seedPending, a.machine.seedBaseline
	if pending && baseline == nil {
		a.machine.seedBaseline = &reported
	}
	a.machine.mu.Unlock()
	if !pending || baseline == nil || reported == "" || reported == *baseline {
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

// HandleVM takes one command of the machine's stream: vm.restart or vm.recreate, carried out beside
// the passes, one change at a time, with Symphony's reason on the status page. The command is acked
// when taken; how it ended goes to Symphony with the next report. Any other command is refused: a
// machine takes no run.
func (a *Agent) HandleVM(ctx context.Context, command commands.Command) error {
	var body struct {
		Reason string `json:"reason"`
	}
	_ = json.Unmarshal(command.Data, &body)
	switch command.Type {
	case "vm.restart", "vm.recreate":
	default:
		return fmt.Errorf("a machine takes no %s", command.Type)
	}
	a.Board.Record("Symphony asked: "+command.Type, body.Reason)
	a.machine.work.Add(1)
	go func() {
		defer a.machine.work.Done()
		a.machine.changing.Lock()
		defer a.machine.changing.Unlock()
		a.changeVM(ctx, command.Type, body.Reason)
	}()
	return nil
}

func (a *Agent) changeVM(ctx context.Context, step, reason string) {
	var err error
	var done string
	if step == "vm.restart" {
		a.Board.Doing("Restarting VM")
		err, done = a.VM.Restart(ctx), "Restarted the host VM"
	} else {
		a.Board.Doing("Recreating VM")
		done = "Recreated the host VM"
		var userData string
		if userData, err = a.hostVMUserData(ctx); err == nil {
			err = a.VM.Recreate(ctx, userData)
		}
	}
	a.Board.Doing("")
	a.recordOutcome(step, err)
	if err != nil {
		a.Log.Printf("%s: %v", step, err)
		a.Board.Record(fmt.Sprintf("Could not carry out %s: %v", step, err), reason)
		return
	}
	a.Log.Printf("%s: %s", step, done)
	a.Board.Record(done, reason)
}

// recordOutcome keeps how step ended for the next report. A recreate that failed may have removed
// the VM: the VM is prepared again (created when missing) after PrepareRetry. One that worked made a
// new seed.
func (a *Agent) recordOutcome(step string, err error) {
	outcome := &manifest.HostVMCommand{Type: step, OK: err == nil}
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
		a.machine.nextPrepare = time.Now().Add(PrepareRetry)
		return
	}
	a.awaitSeedRemoval()
}

func (a *Agent) hostVMUserData(ctx context.Context) (string, error) {
	enrolment, err := a.client.HostVMEnrolment(ctx)
	if err != nil {
		return "", fmt.Errorf("the host VM's enrolment: %w", err)
	}
	return enrolment.UserData, nil
}
