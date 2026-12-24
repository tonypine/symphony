package agent

import (
	"context"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/hostvm"
	"github.com/tonypine/symphony/host_agent/internal/hyperv"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/status"
)

// fakeVM is a host VM that keeps what it was asked; fail makes the named step fail.
type fakeVM struct {
	mu       sync.Mutex
	exists   bool
	state    string
	calls    []string
	userData string
	settings hyperv.Settings
	// owner is the enrolment the VM was made for.
	owner hyperv.Owner
	fail  map[string]error
	// unfinished: its making never ended; leftDisk is a disk with no VM.
	unfinished bool
	leftDisk   string
	// stopped: it was stopped on purpose (Stop).
	stopped bool
	// hardware is the machine's, or why it can't be read.
	hardware    string
	hardwareErr error
	// hold, when set, keeps a restart going until it is closed.
	hold chan struct{}
	// holdDelete, when set, keeps a deletion going until it is closed.
	holdDelete chan struct{}
	// platform is what the VM runs: empty as a Windows machine's tests leave it, macos as a Mac's.
	platform string
	// address is the guest's address the VM reports.
	address string
	// imageDisk is the least disk a VM made now has, which the driver reports.
	imageDisk int
	// provisioning, when set, runs while Create provisions the VM: it exists, with no owner yet, as
	// a Mac's does until its provisioning is synced.
	provisioning func()
}

func (f *fakeVM) call(name string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, name)
	return f.fail[name]
}

func (f *fakeVM) seen() string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return strings.Join(f.calls, " ")
}

func (f *fakeVM) LockDown(context.Context) error        { return f.call("lockdown") }
func (f *fakeVM) RemoveSeed(context.Context) error      { return f.call("seed") }
func (f *fakeVM) EnsureNetwork(context.Context) error   { return f.call("network") }
func (f *fakeVM) EnsureAutoStart(context.Context) error { return f.call("autostart") }
func (f *fakeVM) FetchImage(context.Context) error      { return f.call("image") }
func (f *fakeVM) GuestPlatform() string                 { return f.platform }
func (f *fakeVM) Inspect(context.Context) (hyperv.State, error) {
	if err := f.call("inspect"); err != nil {
		return hyperv.State{}, err
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if !f.exists {
		return hyperv.State{ImageDiskGB: f.imageDisk, Unfinished: f.unfinished, LeftDisk: f.leftDisk, Stopped: f.stopped}, nil
	}
	return hyperv.State{
		Exists: true, State: f.state, Heartbeat: "OkApplicationsUnknown", GuestReachable: true, Address: f.address,
		CPUCores: f.settings.CPUCores, MemoryGB: f.settings.MemoryGB, DiskGB: f.settings.DiskGB, Owner: f.owner, ImageDiskGB: f.imageDisk, Unfinished: f.unfinished, Stopped: f.stopped,
	}, nil
}
func (f *fakeVM) Create(_ context.Context, provisioning hostvm.Provisioning, settings hyperv.Settings, owner hyperv.Owner) error {
	if err := f.call("create"); err != nil {
		return err
	}
	f.mu.Lock()
	f.exists, f.state, f.userData, f.settings, f.owner = true, "Running", provisioning.Identity, settings, hyperv.Owner{}
	during := f.provisioning
	f.mu.Unlock()
	if during != nil {
		during()
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if err := f.fail["provision"]; err != nil {
		f.exists = false
		return err
	}
	f.owner = owner
	return nil
}
func (f *fakeVM) SetOwner(_ context.Context, owner hyperv.Owner) error {
	if err := f.call("owner"); err != nil {
		return err
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	f.owner, f.unfinished = owner, false
	return nil
}
func (f *fakeVM) Hardware(context.Context) (string, error) { return f.hardware, f.hardwareErr }
func (f *fakeVM) Finished() error {
	f.mu.Lock()
	f.unfinished = false
	f.mu.Unlock()
	return f.call("finished")
}
func (f *fakeVM) Reconfigure(_ context.Context, settings hyperv.Settings) error {
	if err := f.call("reconfigure"); err != nil {
		return err
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	f.settings = settings
	return nil
}
func (f *fakeVM) Restart(context.Context) error {
	if f.hold != nil {
		<-f.hold
	}
	return f.call("restart")
}
func (f *fakeVM) Stop(context.Context) error {
	if err := f.call("stop"); err != nil {
		return err
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	f.state, f.stopped = "Off", true
	return nil
}
func (f *fakeVM) Start(context.Context) error {
	if err := f.call("start"); err != nil {
		return err
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	f.state, f.stopped = "Running", false
	return nil
}
func (f *fakeVM) Recreate(_ context.Context, provisioning hostvm.Provisioning, settings hyperv.Settings, owner hyperv.Owner) error {
	if err := f.call("recreate"); err != nil {
		return err
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	f.exists, f.state, f.userData, f.settings, f.owner, f.unfinished = true, "Running", provisioning.Identity, settings, owner, false
	return nil
}
func (f *fakeVM) Delete(ctx context.Context) error {
	if f.holdDelete != nil {
		select {
		case <-f.holdDelete:
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	if err := f.call("delete"); err != nil {
		return err
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	f.exists, f.state, f.owner, f.unfinished, f.leftDisk, f.stopped = false, "", hyperv.Owner{}, false, "", false
	return nil
}

// madeForThisMachine is the enrolment of the machine these tests enrol (hst_1) and of its host VM.
var madeForThisMachine = hyperv.Owner{MachineID: "hst_1", HostID: "hst_vm"}

// chosen are the host VM's settings a person chose, as Symphony answers them.
var chosen = channel.Settings{CPUCores: 4, MemoryGB: 8, DiskGB: 60}

// machineAgent is a machine's agent whose host VM's settings are chosen.
func machineAgent(t *testing.T, fake *symphony, vm VM) *Agent {
	t.Helper()
	a, _ := setup(t, fake, &docker{})
	a.VM = vm
	a.Board = status.NewBoard("0.3.0")
	a.Kind = machineKind
	current := chosen
	a.firstVM().keepSettings(&channel.VMSettings{Current: &current})
	return a
}

func eventually(t *testing.T, what string, done func() bool) {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for !done() {
		if time.Now().After(deadline) {
			t.Fatalf("never: %s", what)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

const restartCommand = "id: 41\ndata: {\"id\":41,\"type\":\"vm.restart\",\"host_id\":\"hst_vm\",\"reason\":\"The host has not reported for 4 minutes while its machine does.\"}\n\n"

func TestAMachineEnrolsAsOneCreatesItsVMReportsItAndRestartsItWhenSymphonySays(t *testing.T) {
	fake := &symphony{commands: restartCommand, hostVM: `{"host_id":"hst_vm","name":"symphony-host","status":"Restarting host","last_reported_at":null,"slots_used":0}`}
	vm := &fakeVM{address: hyperv.GuestAddress}
	a := machineAgent(t, fake, vm)
	a.Kind = ""
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- a.Run(ctx) }()

	eventually(t, "the restart is acked and carried out", func() bool {
		fake.mu.Lock()
		defer fake.mu.Unlock()
		return len(fake.acks) == 1 && strings.Contains(vm.seen(), "restart") && len(fake.reports) > 0
	})
	eventually(t, "the restart is on the board", func() bool {
		for _, event := range a.Board.Snapshot().Events {
			if event.Text == "Restarted the host VM" && strings.Contains(event.Reason, "has not reported") {
				return true
			}
		}
		return false
	})
	// Read before the cancel: a report the cancel cuts short leaves Symphony unreachable on the board.
	eventually(t, "the board says Symphony and the VM", func() bool {
		snapshot := a.Board.Snapshot()
		return snapshot.SymphonyReachable && snapshot.HostVM != nil && snapshot.HostVM.Status == "Restarting host" && snapshot.VM.State == "Running"
	})
	cancel()
	if err := <-done; err != nil {
		t.Fatal(err)
	}

	if fake.kind != "machine" || fake.vmEnrolments != 1 || vm.userData != "#cloud-config\n" || vm.settings != hyperv.Settings(chosen) {
		t.Fatalf("kind %q, enrolments %d, user data %q, settings %+v", fake.kind, fake.vmEnrolments, vm.userData, vm.settings)
	}
	// The start's preparation runs beside the passes, whose inspections may come between any two of its calls.
	prepared := strings.ReplaceAll(vm.seen()+" ", "inspect ", "")
	if !strings.Contains(prepared, "lockdown network image ") || strings.Count(vm.seen(), "create") != 1 {
		t.Fatalf("calls = %s", vm.seen())
	}
	fake.mu.Lock()
	report := fake.reports[len(fake.reports)-1]
	fake.mu.Unlock()
	if report.HostVM == nil || report.HostVM.State != "Running" || !report.HostVM.GuestReachable || report.HostVM.Address != hyperv.GuestAddress || report.Capacity != nil || report.AgentStartedAt == "" {
		t.Fatalf("report = %+v, host VM %+v", report, report.HostVM)
	}
}

func TestAnExistingVMHasItsNetworkAndAutoStartAssertedAtStart(t *testing.T) {
	fake := &symphony{}
	vm := &fakeVM{exists: true, owner: madeForThisMachine, state: "Off"}
	a := machineAgent(t, fake, vm)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	_ = a.firstVM().prepare(context.Background())
	if vm.seen() != "lockdown network inspect autostart" || fake.vmEnrolments != 0 {
		t.Fatalf("calls = %s, enrolments %d", vm.seen(), fake.vmEnrolments)
	}
	a.MachinePass(context.Background())
	if light, line := status.Summary(a.Board.Snapshot()); light != status.Amber || line != "Host VM off" {
		t.Fatalf("tray = %s %q", light, line)
	}
}

func TestAVMThatCannotBePreparedIsReportedAndTriedAgainLater(t *testing.T) {
	defer func(previous time.Duration) { PrepareRetry = previous }(PrepareRetry)
	fake := &symphony{}
	vm := &fakeVM{fail: map[string]error{"create": errors.New("qemu-img could not convert the cloud image")}}
	a := machineAgent(t, fake, vm)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	PrepareRetry = time.Hour
	_ = a.firstVM().prepare(context.Background())
	a.MachinePass(context.Background())
	if strings.Count(vm.seen(), "create") != 1 {
		t.Fatalf("tried again too soon: %s", vm.seen())
	}
	report := fake.reports[len(fake.reports)-1]
	if report.HostVM.State != "Missing" || !strings.Contains(report.Error, "qemu-img") {
		t.Fatalf("report = %+v", report)
	}
	// The installer's window shows it on the step the agent stopped at.
	if snapshot := a.Board.Snapshot(); !strings.Contains(snapshot.VMError, "qemu-img") || snapshot.VMStage != nil {
		t.Fatalf("board = %+v", snapshot)
	}

	PrepareRetry = 0
	vm.fail = nil
	_ = a.firstVM().prepare(context.Background())
	a.MachinePass(context.Background())
	if strings.Count(vm.seen(), "create") != 2 || fake.reports[len(fake.reports)-1].Error != "" || a.Board.Snapshot().VMError != "" {
		t.Fatalf("calls = %s, report %+v", vm.seen(), fake.reports[len(fake.reports)-1])
	}
	if strings.Count(vm.seen(), "create") != 2 {
		t.Fatalf("a prepared VM is not prepared again: %s", vm.seen())
	}
}

// A creation that keeps failing is tried again later each time: the wait doubles per failure in a
// row, up to MaxCreationRetry, and the error says how many tries failed. One that works starts the
// count again. A failure that is not the creation's waits PrepareRetry.
func TestACreationThatKeepsFailingBacksOffUntilOneWorks(t *testing.T) {
	defer func(retry, longest time.Duration) { PrepareRetry, MaxCreationRetry = retry, longest }(PrepareRetry, MaxCreationRetry)
	PrepareRetry, MaxCreationRetry = time.Minute, 5*time.Minute
	fake := &symphony{}
	vm := &fakeVM{fail: map[string]error{"create": errors.New("xcodebuild failed")}}
	a := machineAgent(t, fake, vm)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	wait := func() time.Duration {
		a.machine.mu.Lock()
		defer a.machine.mu.Unlock()
		return time.Until(a.machine.first.nextPrepare).Round(time.Minute)
	}
	for try, want := range []time.Duration{time.Minute, 2 * time.Minute, 4 * time.Minute, 5 * time.Minute, 5 * time.Minute} {
		_ = a.firstVM().prepare(context.Background())
		if got := wait(); got != want {
			t.Fatalf("try %d: next in %s, want %s", try+1, got, want)
		}
		if shown := a.Board.Snapshot().VMError; !strings.Contains(shown, fmt.Sprintf("xcodebuild failed (try %d in a row that failed; next try in %s)", try+1, want)) {
			t.Fatalf("try %d: %q", try+1, shown)
		}
	}
	vm.fail = nil
	_ = a.firstVM().prepare(context.Background())
	vm.mu.Lock()
	vm.exists, vm.owner = false, hyperv.Owner{}
	vm.fail = map[string]error{"create": errors.New("xcodebuild failed")}
	vm.mu.Unlock()
	_ = a.firstVM().prepare(context.Background())
	if got := wait(); got != time.Minute || !strings.Contains(a.Board.Snapshot().VMError, "(try 1 in a row that failed") {
		t.Fatalf("after a creation that worked: next in %s, %q", got, a.Board.Snapshot().VMError)
	}
	vm.fail = map[string]error{"network": errors.New("New-NetNat failed")}
	_ = a.firstVM().prepare(context.Background())
	if got := wait(); got != time.Minute || strings.Contains(a.Board.Snapshot().VMError, "in a row") {
		t.Fatalf("a network failure: next in %s, %q", got, a.Board.Snapshot().VMError)
	}
}

// A creation runs beside the report loop: the machine reports all the while, so Symphony never
// takes it for offline, and the VM it is creating, which has no owner yet (a Mac's owner file is
// written once its provisioning is synced), is reported as this machine's, with its figures. Once the
// creation ends, a VM with no owner is another's again.
func TestTheMachineReportsTheVMItIsCreatingAllTheWhile(t *testing.T) {
	fake := &symphony{}
	vm := &fakeVM{}
	a := machineAgent(t, fake, vm)
	a.Kind = ""
	provisioning := make(chan struct{})
	vm.provisioning = func() { <-provisioning }
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- a.Run(ctx) }()

	lastReport := func() manifest.Report {
		fake.mu.Lock()
		defer fake.mu.Unlock()
		if len(fake.reports) == 0 {
			return manifest.Report{}
		}
		return fake.reports[len(fake.reports)-1]
	}
	eventually(t, "reports while the VM is created", func() bool {
		fake.mu.Lock()
		count := len(fake.reports)
		fake.mu.Unlock()
		report := lastReport()
		return count >= 3 && report.HostVM != nil && report.HostVM.State == "Running" && report.HostVM.CPUCores == chosen.CPUCores
	})
	close(provisioning)
	eventually(t, "the VM made and reported", func() bool {
		vm.mu.Lock()
		owned := vm.owner == madeForThisMachine
		vm.mu.Unlock()
		return owned && !a.firstVM().isCreating() && lastReport().HostVM.State == "Running"
	})
	cancel()
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if strings.Count(vm.seen(), "create") != 1 {
		t.Fatalf("calls = %s", vm.seen())
	}

	vm.mu.Lock()
	vm.owner = hyperv.Owner{}
	vm.mu.Unlock()
	a.MachinePass(context.Background())
	if state := lastReport().HostVM.State; state != status.ForeignVM {
		t.Fatalf("a VM with no owner after its creation: %s", state)
	}
}

// New settings while the VM is not made (its creations failed: the disk was too large) have it made
// at once, its backoff forgotten, whether they come in a report's answer or a vm.reconfigure.
func TestNewSettingsForAVMNotMadeHaveItMadeAtOnce(t *testing.T) {
	defer func(previous time.Duration) { PrepareRetry = previous }(PrepareRetry)
	PrepareRetry = time.Hour
	fake := &symphony{}
	vm := &fakeVM{fail: map[string]error{"create": errors.New("no room for the disk")}}
	a := machineAgent(t, fake, vm)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	failTwice := func() {
		_ = a.firstVM().prepare(context.Background())
		_ = a.firstVM().prepare(context.Background())
		a.machine.mu.Lock()
		defer a.machine.mu.Unlock()
		if a.machine.first.failedCreations != 2 || time.Until(a.machine.first.nextPrepare) < time.Hour {
			t.Fatalf("failed %d, next in %s", a.machine.first.failedCreations, time.Until(a.machine.first.nextPrepare))
		}
	}
	isDueNow := func() bool {
		a.machine.mu.Lock()
		defer a.machine.mu.Unlock()
		return a.machine.first.failedCreations == 0 && a.machine.first.nextPrepare.IsZero()
	}
	drainWake := func() bool {
		select {
		case <-a.wakeSignal():
			return true
		default:
			return false
		}
	}

	failTwice()
	drainWake()
	current := chosen
	a.firstVM().keepSettings(&channel.VMSettings{Current: &current})
	if isDueNow() || drainWake() {
		t.Fatal("the same settings again made the VM due")
	}
	smaller := channel.Settings{CPUCores: 4, MemoryGB: 8, DiskGB: 40}
	a.firstVM().keepSettings(&channel.VMSettings{Current: &smaller})
	if !isDueNow() || !drainWake() {
		t.Fatal("new settings in an answer did not make the VM due")
	}

	failTwice()
	drainWake()
	_ = a.HandleVM(context.Background(), commands.Command{Type: "vm.reconfigure", Data: []byte(`{"cpu_cores":2,"memory_gb":4,"disk_gb":40}`)})
	a.machine.work.Wait()
	if !isDueNow() || !drainWake() {
		t.Fatal("a vm.reconfigure with new settings did not make the VM due")
	}

	// The VM made, new settings wake nothing: the reconfigure applies them.
	vm.fail = nil
	_ = a.firstVM().prepare(context.Background())
	drainWake()
	a.firstVM().keepSettings(&channel.VMSettings{Current: &current})
	if drainWake() {
		t.Fatal("new settings of a made VM woke the agent")
	}
}

// Settings that change while a creation runs, which then fails, are tried at once: the failure was
// the old settings', and counts for nothing.
func TestSettingsThatChangeDuringAFailedCreationAreTriedAtOnce(t *testing.T) {
	fake := &symphony{}
	vm := &fakeVM{fail: map[string]error{"provision": errors.New("no room for the disk")}}
	a := machineAgent(t, fake, vm)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	smaller := channel.Settings{CPUCores: 4, MemoryGB: 8, DiskGB: 40}
	vm.provisioning = func() { a.firstVM().keepSettings(&channel.VMSettings{Current: &smaller}) }
	_ = a.firstVM().prepare(context.Background())
	a.machine.mu.Lock()
	failed, next, lastError := a.machine.first.failedCreations, a.machine.first.nextPrepare, a.machine.first.lastError
	a.machine.mu.Unlock()
	if failed != 0 || !next.IsZero() || !strings.Contains(lastError, "no room for the disk (the settings changed meanwhile; next try now, with them)") {
		t.Fatalf("failed %d, next %s, error %q", failed, next, lastError)
	}

	vm.provisioning = nil
	_ = a.firstVM().prepare(context.Background())
	a.machine.mu.Lock()
	failed, next = a.machine.first.failedCreations, a.machine.first.nextPrepare
	a.machine.mu.Unlock()
	if failed != 1 || !next.After(time.Now()) {
		t.Fatalf("the new settings failing: failed %d, next %s", failed, next)
	}
}

// A vm.reconfigure that makes a missing VM due wakes the pass once the change is over, so the pass
// finds the change lock free and makes the VM at once, not at the next interval.
func TestAReconfigureThatMakesAMissingVMDueHasItMadeAtOnce(t *testing.T) {
	defer func(previous time.Duration) { PrepareRetry = previous }(PrepareRetry)
	PrepareRetry = time.Hour
	fake := &symphony{}
	vm := &fakeVM{fail: map[string]error{"create": errors.New("no room for the disk")}}
	a := machineAgent(t, fake, vm)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	if err := a.Start(ctx); err != nil {
		t.Fatal(err)
	}
	_ = a.firstVM().prepare(ctx)
	vm.mu.Lock()
	vm.fail = nil
	vm.mu.Unlock()
	// The machine's loop, its interval an hour: only a wake runs a pass.
	go func() {
		for {
			select {
			case <-ctx.Done():
				return
			case <-a.wakeSignal():
				a.MachinePass(ctx)
			}
		}
	}()
	_ = a.HandleVM(ctx, commands.Command{Type: "vm.reconfigure", Data: []byte(`{"cpu_cores":4,"memory_gb":8,"disk_gb":40}`)})
	eventually(t, "the VM made with the new settings", func() bool {
		vm.mu.Lock()
		defer vm.mu.Unlock()
		return vm.exists && vm.settings.DiskGB == 40
	})
	cancel()
	a.machine.work.Wait()
}

func TestAPassPreparesAVMWhoseRetryIsDue(t *testing.T) {
	fake := &symphony{}
	vm := &fakeVM{fail: map[string]error{"network": errors.New("New-NetNat failed")}}
	a := machineAgent(t, fake, vm)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	a.MachinePass(context.Background())
	a.machine.work.Wait()
	a.MachinePass(context.Background())
	if !strings.Contains(vm.seen(), "lockdown network") || !strings.Contains(fake.reports[1].Error, "New-NetNat") {
		t.Fatalf("calls = %s, report %+v", vm.seen(), fake.reports[1])
	}
	events := a.Board.Snapshot().Events
	if !strings.Contains(events[len(events)-1].Text, "Could not prepare the host VM: New-NetNat failed") {
		t.Fatalf("events = %+v", events)
	}
}

func TestAVMThatCannotBeReadIsReportedUnknown(t *testing.T) {
	fake := &symphony{}
	vm := &fakeVM{exists: true, owner: madeForThisMachine, fail: map[string]error{"inspect": errors.New("Hyper-V is not running")}}
	a := machineAgent(t, fake, vm)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	_ = a.firstVM().prepare(context.Background())
	a.MachinePass(context.Background())
	if report := fake.reports[len(fake.reports)-1]; report.HostVM.State != "Unknown" || !strings.Contains(report.Error, "Hyper-V is not running") {
		t.Fatalf("report = %+v", report)
	}
}

func TestAnUnreachableSymphonyIsOnTheBoard(t *testing.T) {
	fake := &symphony{}
	vm := &fakeVM{exists: true, owner: madeForThisMachine, state: "Running"}
	a := machineAgent(t, fake, vm)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	a.client.BaseURL = "http://127.0.0.1:1/agent"
	a.MachinePass(context.Background())
	if light, line := status.Summary(a.Board.Snapshot()); light != status.Red || line != "Symphony unreachable" {
		t.Fatalf("tray = %s %q", light, line)
	}
}

func TestRecreateTakesAFreshEnrolmentAndAFailedStepIsOnTheBoard(t *testing.T) {
	fake := &symphony{}
	vm := &fakeVM{exists: true, owner: madeForThisMachine, state: "Running", fail: map[string]error{"restart": errors.New("Start-VM failed")}}
	a := machineAgent(t, fake, vm)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	if err := a.HandleVM(ctx, commands.Command{Type: "vm.recreate", Data: []byte(`{"step_id":"vms_1","reason":"still silent"}`)}); err != nil {
		t.Fatal(err)
	}
	if err := a.HandleVM(ctx, commands.Command{Type: "vm.restart", Data: []byte(`{"reason":"silent"}`)}); err != nil {
		t.Fatal(err)
	}
	if err := a.HandleVM(ctx, commands.Command{Type: "run.start"}); err == nil || !strings.Contains(err.Error(), "a machine takes no run.start") {
		t.Fatalf("err = %v", err)
	}
	a.machine.work.Wait()
	if fake.vmEnrolments != 1 || vm.userData != "#cloud-config\n" {
		t.Fatalf("enrolments %d, user data %q", fake.vmEnrolments, vm.userData)
	}
	texts := []string{}
	for _, event := range a.Board.Snapshot().Events {
		texts = append(texts, event.Text+" | "+event.Reason)
	}
	all := strings.Join(texts, "\n")
	for _, want := range []string{"Recreated the host VM | still silent", "Could not carry out vm.restart: Start-VM failed | silent"} {
		if !strings.Contains(all, want) {
			t.Fatalf("missing %q in\n%s", want, all)
		}
	}

	// A recreate whose enrolment Symphony refuses is not carried out.
	tryToRecreateQuickly(t, 20*time.Millisecond)
	a.client.BaseURL = "http://127.0.0.1:1/agent"
	_ = a.HandleVM(ctx, commands.Command{Type: "vm.recreate", Data: []byte(`{"step_id":"vms_1"}`)})
	a.machine.work.Wait()
	if strings.Count(vm.seen(), "recreate") != 1 {
		t.Fatalf("calls = %s", vm.seen())
	}
}

func TestOneChangeAtATimeAndThePassReportsMeanwhile(t *testing.T) {
	fake := &symphony{}
	vm := &fakeVM{exists: true, owner: madeForThisMachine, state: "Running", hold: make(chan struct{})}
	a := machineAgent(t, fake, vm)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	_ = a.HandleVM(ctx, commands.Command{Type: "vm.restart"})
	eventually(t, "the restart is under way", func() bool { return a.Board.Snapshot().Doing == "Restarting VM" })
	// Not yet prepared, but the change holds the VM: the pass reports without waiting.
	a.MachinePass(ctx)
	if len(fake.reports) != 1 || strings.Contains(vm.seen(), "network") {
		t.Fatalf("reports %d, calls %s", len(fake.reports), vm.seen())
	}
	if light, line := status.Summary(a.Board.Snapshot()); light != status.Amber || line != "Restarting VM" {
		t.Fatalf("tray = %s %q", light, line)
	}
	close(vm.hold)
	a.machine.work.Wait()
	if a.Board.Snapshot().Doing != "" {
		t.Fatal("the restart is done")
	}
}

func TestRunMachineEndsWhenEnrolmentIsRefused(t *testing.T) {
	fake := &symphony{enrolled: 1}
	a := machineAgent(t, fake, &fakeVM{})
	a.Board = nil
	if err := a.Run(context.Background()); err == nil || a.Board == nil {
		t.Fatalf("err = %v", err)
	}
}

// How a command ended goes to Symphony with the next report, once. A recreate that failed may have
// removed the VM: it is prepared again, and so created, when its retry is due.
func TestACommandsOutcomeGoesWithTheNextReportAndAFailedRecreateIsPreparedAgain(t *testing.T) {
	defer func(previous time.Duration) { PrepareRetry = previous }(PrepareRetry)
	fake := &symphony{}
	vm := &fakeVM{exists: true, owner: madeForThisMachine, state: "Running", fail: map[string]error{"recreate": errors.New("the cloud image: offline")}}
	a := machineAgent(t, fake, vm)
	ctx := context.Background()
	if err := a.Start(ctx); err != nil {
		t.Fatal(err)
	}
	_ = a.firstVM().prepare(ctx)
	PrepareRetry = 0
	_ = a.HandleVM(ctx, commands.Command{Type: "vm.recreate", Data: []byte(`{"step_id":"vms_1","reason":"still silent"}`)})
	a.machine.work.Wait()
	// The failed recreate removed the VM.
	vm.mu.Lock()
	vm.exists = false
	vm.mu.Unlock()

	a.MachinePass(ctx)
	a.machine.work.Wait()
	first := fake.reports[len(fake.reports)-1]
	if command := first.HostVM.LastCommand; command == nil || command.Type != "vm.recreate" || command.OK || command.Error != "the cloud image: offline" {
		t.Fatalf("host VM = %+v", first.HostVM)
	}
	if strings.Count(vm.seen(), "create") != 2 {
		t.Fatalf("calls = %s", vm.seen())
	}

	a.MachinePass(ctx)
	if next := fake.reports[len(fake.reports)-1].HostVM; next.LastCommand != nil || next.State != "Running" {
		t.Fatalf("an outcome is reported once, and the VM made: %+v", next)
	}

	_ = a.HandleVM(ctx, commands.Command{Type: "vm.restart"})
	a.machine.work.Wait()
	// A report Symphony does not take keeps the outcome for the next one.
	base := a.client.BaseURL
	a.client.BaseURL = "http://127.0.0.1:1/agent"
	a.MachinePass(ctx)
	a.client.BaseURL = base
	a.MachinePass(ctx)
	if command := fake.reports[len(fake.reports)-1].HostVM.LastCommand; command == nil || command.Type != "vm.restart" || !command.OK || command.Error != "" {
		t.Fatalf("command = %+v", command)
	}

	// A failure another command came after before a report carried it goes with the next report beside it, once.
	vm.mu.Lock()
	vm.fail = map[string]error{"reconfigure": errors.New("Resize-VHD failed")}
	vm.mu.Unlock()
	_ = a.HandleVM(ctx, commands.Command{Type: "vm.reconfigure", Data: []byte(`{"cpu_cores":2,"memory_gb":4,"disk_gb":120}`)})
	_ = a.HandleVM(ctx, commands.Command{Type: "vm.start", Data: []byte(`{"step_id":"vms_2"}`)})
	a.machine.work.Wait()
	a.MachinePass(ctx)
	reported := fake.reports[len(fake.reports)-1].HostVM
	if command := reported.LastCommand; command == nil || command.Type != "vm.start" || command.StepID != "vms_2" {
		t.Fatalf("command = %+v", command)
	}
	if len(reported.EarlierFailures) != 1 || *reported.EarlierFailures[0] != (manifest.HostVMCommand{Type: "vm.reconfigure", Error: "Resize-VHD failed"}) {
		t.Fatalf("earlier failures = %+v", reported.EarlierFailures)
	}
	a.MachinePass(ctx)
	if next := fake.reports[len(fake.reports)-1].HostVM; next.LastCommand != nil || len(next.EarlierFailures) != 0 {
		t.Fatalf("reported twice: %+v", next)
	}
}

// The seed is removed once the host has reported after the VM was made: Symphony's answer shows a
// last report other than the one it showed first after that.
func TestTheSeedIsRemovedOnceTheHostHasReported(t *testing.T) {
	fake := &symphony{hostVM: `{"host_id":"hst_vm","name":"symphony-host","status":null,"last_reported_at":"2026-12-07T08:00:00Z","slots_used":0}`}
	vm := &fakeVM{}
	a := machineAgent(t, fake, vm)
	ctx := context.Background()
	if err := a.Start(ctx); err != nil {
		t.Fatal(err)
	}
	_ = a.firstVM().prepare(ctx)
	a.MachinePass(ctx)
	a.MachinePass(ctx)
	if strings.Contains(vm.seen(), "seed") {
		t.Fatalf("the host has not reported since the VM was made: %s", vm.seen())
	}

	fake.mu.Lock()
	fake.hostVM = `{"host_id":"hst_vm","name":"symphony-host","status":null,"last_reported_at":"2026-12-07T09:05:00Z","slots_used":0}`
	fake.mu.Unlock()
	vm.mu.Lock()
	vm.fail = map[string]error{"seed": errors.New("Remove-VMHardDiskDrive failed")}
	vm.mu.Unlock()
	a.MachinePass(ctx)
	events := a.Board.Snapshot().Events
	if !strings.Contains(events[len(events)-1].Text, "Could not remove the host VM's seed") {
		t.Fatalf("events = %+v", events)
	}
	vm.mu.Lock()
	vm.fail = nil
	vm.mu.Unlock()
	a.MachinePass(ctx)
	a.MachinePass(ctx)
	if strings.Count(vm.seen(), "seed") != 2 {
		t.Fatalf("removed once it worked: %s", vm.seen())
	}

	// A recreate makes a new seed, removed again once the new VM's host reports; a change in
	// progress is not waited for.
	_ = a.HandleVM(ctx, commands.Command{Type: "vm.recreate", Data: []byte(`{"step_id":"vms_1"}`)})
	a.machine.work.Wait()
	a.MachinePass(ctx)
	fake.mu.Lock()
	fake.hostVM = `{"host_id":"hst_vm","name":"symphony-host","status":null,"last_reported_at":"2026-12-07T09:20:00Z","slots_used":0}`
	fake.mu.Unlock()
	a.machine.first.changing.Lock()
	a.MachinePass(ctx)
	a.machine.first.changing.Unlock()
	if strings.Count(vm.seen(), "seed") != 2 {
		t.Fatalf("a change in progress holds the VM: %s", vm.seen())
	}
	a.MachinePass(ctx)
	if strings.Count(vm.seen(), "seed") != 3 {
		t.Fatalf("calls = %s", vm.seen())
	}
}

// The status page says the host VM has reported only once a report newer than the VM is answered:
// an earlier one (of the VM a recreate replaced, or of the one before this start) does not count.
func TestTheBoardSaysTheHostVMReportedOnlyAfterTheVMWasMade(t *testing.T) {
	reportedAt := func(fake *symphony, at string) {
		fake.mu.Lock()
		defer fake.mu.Unlock()
		fake.hostVM = `{"host_id":"hst_vm","name":"symphony-host","status":null,"last_reported_at":"` + at + `","slots_used":0}`
	}
	fake := &symphony{}
	reportedAt(fake, "2026-12-07T08:00:00Z")
	vm := &fakeVM{}
	a := machineAgent(t, fake, vm)
	ctx := context.Background()
	if err := a.Start(ctx); err != nil {
		t.Fatal(err)
	}
	_ = a.firstVM().prepare(ctx)
	a.MachinePass(ctx)
	a.MachinePass(ctx)
	if a.Board.Snapshot().HostVMReported {
		t.Fatal("a report from before the VM was made counts for nothing")
	}
	reportedAt(fake, "2026-12-07T09:05:00Z")
	a.MachinePass(ctx)
	if !a.Board.Snapshot().HostVMReported {
		t.Fatal("the host reported after the VM was made")
	}

	_ = a.HandleVM(ctx, commands.Command{Type: "vm.recreate", Data: []byte(`{"step_id":"vms_1"}`)})
	a.machine.work.Wait()
	if a.Board.Snapshot().HostVMReported {
		t.Fatal("the recreated VM has not reported yet")
	}
	a.MachinePass(ctx)
	if a.Board.Snapshot().HostVMReported {
		t.Fatal("the report before the recreate counts for nothing")
	}
	reportedAt(fake, "2026-12-07T09:20:00Z")
	a.MachinePass(ctx)
	if !a.Board.Snapshot().HostVMReported {
		t.Fatal("the recreated VM's host reported")
	}
}

// A recreate Symphony asked for while the VM was being made (the start's replacement of a VM never
// finished) leaves the new VM as it is.
func TestARecreateAskedBeforeTheVMWasMadeLeavesTheNewVM(t *testing.T) {
	fake := &symphony{}
	vm := &fakeVM{exists: true, state: "Off"}
	a := machineAgent(t, fake, vm)
	ctx := context.Background()
	if err := a.Start(ctx); err != nil {
		t.Fatal(err)
	}
	a.machine.first.changing.Lock()
	_ = a.HandleVM(ctx, commands.Command{Type: "vm.recreate", Data: []byte(`{"step_id":"vms_1"}`)})
	_ = a.firstVM().prepare(ctx)
	a.machine.first.changing.Unlock()
	a.machine.work.Wait()
	if strings.Count(vm.seen(), "recreate") != 1 || fake.vmEnrolments != 1 {
		t.Fatalf("calls = %s, enrolments %d", vm.seen(), fake.vmEnrolments)
	}
	if command := a.machine.first.lastCommand; command == nil || command.Type != "vm.recreate" || !command.OK {
		t.Fatalf("outcome = %+v", command)
	}

	// One asked after the VM was made recreates it.
	_ = a.HandleVM(ctx, commands.Command{Type: "vm.recreate", Data: []byte(`{"step_id":"vms_1"}`)})
	a.machine.work.Wait()
	if strings.Count(vm.seen(), "recreate") != 2 {
		t.Fatalf("calls = %s", vm.seen())
	}
}

// A VM made for another pairing is reported as foreign, with none of its figures; a machine whose identity names no host prepares nothing.
func TestAForeignVMIsReportedAsForeignAndAnIdentityWithNoHostPreparesNothing(t *testing.T) {
	fake := &symphony{}
	vm := &fakeVM{exists: true, state: "Running", owner: hyperv.Owner{MachineID: "hst_old"}}
	a := machineAgent(t, fake, vm)
	a.machine.first.settings = nil
	ctx := context.Background()
	if err := a.Start(ctx); err != nil {
		t.Fatal(err)
	}
	a.MachinePass(ctx)
	report := fake.reports[len(fake.reports)-1]
	if report.HostVM == nil || report.HostVM.State != status.ForeignVM || report.HostVM.GuestReachable || report.HostVM.CPUCores != 0 {
		t.Fatalf("host VM = %+v", report.HostVM)
	}
	if board := a.Board.Snapshot().VM; board.State != status.ForeignVM || board.GuestReachable {
		t.Fatalf("board VM = %+v", board)
	}

	a.machine.mu.Lock()
	a.hostID = ""
	a.machine.mu.Unlock()
	before := vm.seen()
	_ = a.firstVM().prepare(ctx)
	if vm.seen() != before || a.machine.first.prepared || a.machine.first.lastError != errNoMachineID.Error() {
		t.Fatalf("calls = %s, error %q", vm.seen(), a.machine.first.lastError)
	}
}

func TestAFolderThatCannotBeLockedDownStopsThePreparation(t *testing.T) {
	fake := &symphony{}
	vm := &fakeVM{fail: map[string]error{"lockdown": errors.New("icacls could not lock down the host VM's folder")}}
	a := machineAgent(t, fake, vm)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	_ = a.firstVM().prepare(context.Background())
	a.MachinePass(context.Background())
	if strings.Contains(vm.seen(), "create") || !strings.Contains(fake.reports[0].Error, "icacls") {
		t.Fatalf("calls = %s, report %+v", vm.seen(), fake.reports[0])
	}
}

const unchosen = `{"current":null,"wanted":null,"failed":"","limits":{"cpu_cores":{"min":1,"max":14}},"suggested":{"cpu_cores":4,"memory_gb":8,"disk_gb":100}}`

// A machine installed without a token waits for the code a person types on its setup page; its host
// VM is made once the person has chosen its settings.
func TestAMachineWithoutATokenPairsWithACodeAndMakesItsVMOnceItsSettingsAreChosen(t *testing.T) {
	fake := &symphony{vmSettings: unchosen}
	vm := &fakeVM{}
	a, logs := setup(t, fake, &docker{})
	_ = os.Remove(filepath.Join(a.ConfigDir, "enrolment-token"))
	a.VM, a.Board = vm, status.NewBoard("0.3.0")
	a.Hostname = func() (string, error) { return "tony-pc", nil }
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- a.Run(ctx) }()

	eventually(t, "the machine waits for its code", func() bool { return a.Board.Snapshot().WaitingForPairing })
	if light, line := status.Summary(a.Board.Snapshot()); light != status.Amber || line != "Not paired yet" {
		t.Fatalf("tray = %s %q", light, line)
	}
	if err := a.ChangeVMSettings(ctx, chosen); !errors.Is(err, ErrNotPaired) {
		t.Fatalf("a change before pairing: %v", err)
	}
	var refused *channel.RefusedError
	if err := a.Pair(ctx, "WRNG-CODE"); !errors.As(err, &refused) || refused.Message != "Symphony knows no such code." || a.Paired() {
		t.Fatalf("a wrong code: %v, paired %v", err, a.Paired())
	}

	if err := a.Pair(ctx, "K7MP-2XQD"); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(filepath.Join(a.StateDir, "credential.json"))
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("the identity is its owner's only: %v %v", info, err)
	}
	fake.mu.Lock()
	facts := fake.pairings[1]
	fake.mu.Unlock()
	if facts["name"] != "tony-pc" || facts["agent_version"] != "0.1.0" || facts["cpu_cores"] != float64(4) || facts["memory_gb"] != float64(8) {
		t.Fatalf("facts = %v", facts)
	}
	if err := a.Pair(ctx, "K7MP-2XQD"); !errors.Is(err, ErrAlreadyPaired) {
		t.Fatalf("paired twice: %v", err)
	}
	if settings := a.VMSettings(); settings == nil || settings.Suggested.CPUCores != 4 || settings.Current != nil {
		t.Fatalf("the settings Symphony answered: %+v", settings)
	}

	eventually(t, "the paired machine reports", func() bool {
		fake.mu.Lock()
		defer fake.mu.Unlock()
		return len(fake.reports) > 1
	})
	if strings.Contains(vm.seen(), "create") || a.Board.Snapshot().WaitingForPairing {
		t.Fatalf("no VM before its settings are chosen: %s", vm.seen())
	}
	if light, line := status.Summary(a.Board.Snapshot()); light != status.Amber || line != "Choose the host VM's settings" {
		t.Fatalf("tray = %s %q", light, line)
	}
	fake.mu.Lock()
	last := fake.reports[len(fake.reports)-1]
	fake.mu.Unlock()
	if strings.Contains(a.Board.Snapshot().SymphonyError, "settings") || last.Error != "" {
		t.Fatalf("settings not chosen yet is no error: %+v", last)
	}

	if err := a.ChangeVMSettings(ctx, channel.Settings{CPUCores: 4, MemoryGB: 8, DiskGB: 10}); !errors.As(err, &refused) || refused.Message != "Disk must be from 100 to 480 GB." {
		t.Fatalf("refused settings: %v", err)
	}
	if err := a.ChangeVMSettings(ctx, channel.Settings{CPUCores: 4, MemoryGB: 8, DiskGB: 120}); err != nil {
		t.Fatal(err)
	}
	eventually(t, "the VM is made with the chosen settings", func() bool {
		vm.mu.Lock()
		defer vm.mu.Unlock()
		return vm.exists && vm.settings == hyperv.Settings{CPUCores: 4, MemoryGB: 8, DiskGB: 120}
	})
	cancel()
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if strings.Contains(logs.String(), "K7MP") || !strings.Contains(logs.String(), "paired as tony-pc") {
		t.Fatalf("the code is never logged:\n%s", logs.String())
	}
}

func TestAPairingSymphonyDoesNotAnswerChangesNothing(t *testing.T) {
	a, _ := setup(t, &symphony{}, &docker{})
	_ = os.WriteFile(filepath.Join(a.ConfigDir, "url"), []byte("http://127.0.0.1:1/agent\n"), 0o644)
	a.Board = status.NewBoard("0.3.0")
	a.Board.WaitingForPairing(true)
	err := a.Pair(context.Background(), "K7MP-2XQD")
	var unanswered *url.Error
	if !errors.As(err, &unanswered) || a.Paired() || !a.Board.Snapshot().WaitingForPairing {
		t.Fatalf("err = %v, paired %v", err, a.Paired())
	}
	if _, err := os.Stat(filepath.Join(a.StateDir, "credential.json")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("no identity is kept: %v", err)
	}
	_ = os.Remove(filepath.Join(a.ConfigDir, "url"))
	if err := a.Pair(context.Background(), "K7MP-2XQD"); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("no url: %v", err)
	}
	a.Hostname = func() (string, error) { return "", errors.New("no hostname") }
	_ = os.WriteFile(filepath.Join(a.ConfigDir, "url"), []byte("http://127.0.0.1:1/agent\n"), 0o644)
	if err := a.Pair(context.Background(), "K7MP-2XQD"); err == nil || err.Error() != "no hostname" {
		t.Fatalf("no hostname: %v", err)
	}
}

func TestAMachineStoppedWhileWaitingForItsCodeEnds(t *testing.T) {
	a, _ := setup(t, &symphony{}, &docker{})
	_ = os.Remove(filepath.Join(a.ConfigDir, "enrolment-token"))
	a.VM, a.Board = &fakeVM{}, status.NewBoard("0.3.0")
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- a.RunMachine(ctx) }()
	eventually(t, "the machine waits", func() bool { return a.Board.Snapshot().WaitingForPairing })
	cancel()
	if err := <-done; err != nil {
		t.Fatal(err)
	}
}

// vm.reconfigure gives the VM its settings, stopped and started again, and they are the ones a
// recreate makes the VM with; how it ended goes with the next report.
func TestReconfigureGivesTheVMItsSettings(t *testing.T) {
	fake := &symphony{}
	vm := &fakeVM{exists: true, owner: madeForThisMachine, state: "Running"}
	a := machineAgent(t, fake, vm)
	ctx := context.Background()
	if err := a.Start(ctx); err != nil {
		t.Fatal(err)
	}
	reconfigure := commands.Command{Type: "vm.reconfigure", Data: []byte(`{"id":7,"type":"vm.reconfigure","host_id":"hst_machine","cpu_cores":6,"memory_gb":12,"disk_gb":120}`)}
	if err := a.HandleVM(ctx, reconfigure); err != nil {
		t.Fatal(err)
	}
	a.machine.work.Wait()
	wanted := channel.Settings{CPUCores: 6, MemoryGB: 12, DiskGB: 120}
	if vm.settings != hyperv.Settings(wanted) || *a.VMSettings().Current != wanted || *a.Board.Snapshot().Settings.Current != wanted {
		t.Fatalf("vm %+v, kept %+v", vm.settings, a.VMSettings().Current)
	}
	events := a.Board.Snapshot().Events
	if text := events[len(events)-1].Text; text != "Applied the host VM's settings: 6 cores, 12 GB memory, 120 GB disk" {
		t.Fatalf("event = %q", text)
	}
	a.MachinePass(ctx)
	if command := fake.reports[len(fake.reports)-1].HostVM.LastCommand; command == nil || command.Type != "vm.reconfigure" || !command.OK {
		t.Fatalf("command = %+v", command)
	}
	// The report says the VM's figures, which settle the change when the outcome is lost.
	if reported := fake.reports[len(fake.reports)-1].HostVM; reported.CPUCores != 6 || reported.MemoryGB != 12 || reported.DiskGB != 120 {
		t.Fatalf("host_vm = %+v", reported)
	}

	// Sent again after a restart, to a VM that has the settings already: it is left running, and done.
	_ = a.HandleVM(ctx, reconfigure)
	a.machine.work.Wait()
	if strings.Count(vm.seen(), "reconfigure") != 1 {
		t.Fatalf("a VM with the settings is not stopped again: %s", vm.seen())
	}
	a.MachinePass(ctx)
	if command := fake.reports[len(fake.reports)-1].HostVM.LastCommand; command == nil || !command.OK {
		t.Fatalf("command = %+v", command)
	}

	_ = a.HandleVM(ctx, commands.Command{Type: "vm.recreate", Data: []byte(`{"step_id":"vms_1"}`)})
	a.machine.work.Wait()
	if vm.settings != hyperv.Settings(wanted) || strings.Count(vm.seen(), "recreate") != 1 {
		t.Fatalf("a recreate makes the VM with its settings: %+v, %s", vm.settings, vm.seen())
	}

	vm.mu.Lock()
	vm.fail = map[string]error{"reconfigure": errors.New("Resize-VHD failed")}
	vm.mu.Unlock()
	_ = a.HandleVM(ctx, commands.Command{Type: "vm.reconfigure", Data: []byte(`{"cpu_cores":2,"memory_gb":4,"disk_gb":120}`)})
	a.machine.work.Wait()
	a.MachinePass(ctx)
	if command := fake.reports[len(fake.reports)-1].HostVM.LastCommand; command.OK || command.Error != "Resize-VHD failed" || *a.VMSettings().Current != wanted {
		t.Fatalf("command = %+v, kept %+v", command, a.VMSettings().Current)
	}

	// A VM not made yet takes the settings when it is made.
	vm.mu.Lock()
	vm.exists, vm.fail = false, nil
	vm.mu.Unlock()
	_ = a.HandleVM(ctx, commands.Command{Type: "vm.reconfigure", Data: []byte(`{"cpu_cores":2,"memory_gb":4,"disk_gb":120}`)})
	a.machine.work.Wait()
	if strings.Count(vm.seen(), "reconfigure") != 2 || a.VMSettings().Current.CPUCores != 2 {
		t.Fatalf("calls = %s, kept %+v", vm.seen(), a.VMSettings().Current)
	}
	vm.mu.Lock()
	vm.fail = map[string]error{"inspect": errors.New("Hyper-V is not running")}
	vm.mu.Unlock()
	_ = a.HandleVM(ctx, commands.Command{Type: "vm.reconfigure", Data: []byte(`{"cpu_cores":3,"memory_gb":4,"disk_gb":120}`)})
	a.machine.work.Wait()
	if a.VMSettings().Current.CPUCores != 2 {
		t.Fatal("a VM that cannot be read is not reconfigured")
	}

	// Without settings a recreate is refused, and so is the VM's creation.
	a.machine.mu.Lock()
	a.machine.first.settings = nil
	a.machine.mu.Unlock()
	vm.mu.Lock()
	vm.fail = nil
	vm.mu.Unlock()
	_ = a.HandleVM(ctx, commands.Command{Type: "vm.recreate", Data: []byte(`{"step_id":"vms_1"}`)})
	a.machine.work.Wait()
	if strings.Count(vm.seen(), "recreate") != 1 || fake.vmEnrolments != 1 {
		t.Fatalf("calls = %s", vm.seen())
	}
}

// A VM left by an earlier enrolment (another pairing, another Symphony) may hold data no one here knows
// of: it is kept, and the machine reports why it has no host VM.
func TestAVMMadeForAnotherEnrolmentIsKept(t *testing.T) {
	for name, vm := range map[string]*fakeVM{
		"another pairing's":           {exists: true, state: "Running", owner: hyperv.Owner{MachineID: "hst_old", HostID: "hst_old_vm"}},
		"another pairing's, off":      {exists: true, state: "Off", owner: hyperv.Owner{MachineID: "hst_old"}},
		"one that runs with no notes": {exists: true, state: "Running", platform: hostvm.PlatformLinux},
		"one that is off, no notes":   {exists: true, state: "Off", platform: hostvm.PlatformLinux},
		"one that starts, no notes":   {exists: true, state: "Starting", platform: hostvm.PlatformLinux},
		"one saved, no notes":         {exists: true, state: "Saved", platform: hostvm.PlatformLinux},
		"a Mac's, its owner lost":     {exists: true, state: "Running", platform: hostvm.PlatformMacOS},
	} {
		t.Run(name, func(t *testing.T) {
			fake := &symphony{}
			a := machineAgent(t, fake, vm)
			if err := a.Start(context.Background()); err != nil {
				t.Fatal(err)
			}
			_ = a.firstVM().prepare(context.Background())
			if vm.seen() != "lockdown network inspect" || fake.vmEnrolments != 0 || a.machine.first.prepared {
				t.Fatalf("calls = %s, enrolments %d", vm.seen(), fake.vmEnrolments)
			}
			a.MachinePass(context.Background())
			if last := fake.reports[len(fake.reports)-1]; !strings.Contains(last.Error, "not made for this pairing and may hold an environment's data, so it is kept") {
				t.Fatalf("report = %+v", last)
			}
		})
	}
}

// One whose making never ended (the agent's own note says so) is replaced at the agent's start, the host
// VM enrolled and the VM recreated with its cloud-init. The one made for this enrolment is kept at the
// next start.
func TestAVMNeverFinishedIsReplacedAtStart(t *testing.T) {
	for name, leftover := range map[string]hyperv.Owner{"no owner": {}} {
		t.Run(name, func(t *testing.T) {
			fake := &symphony{}
			vm := &fakeVM{exists: true, state: "Running", owner: leftover, unfinished: true, userData: "#cloud-config old\n"}
			a := machineAgent(t, fake, vm)
			if err := a.Start(context.Background()); err != nil {
				t.Fatal(err)
			}
			_ = a.firstVM().prepare(context.Background())
			if vm.seen() != "lockdown network inspect image recreate" || fake.vmEnrolments != 1 {
				t.Fatalf("calls = %s, enrolments %d", vm.seen(), fake.vmEnrolments)
			}
			if vm.owner != madeForThisMachine || vm.userData != "#cloud-config\n" || vm.settings != hyperv.Settings(chosen) {
				t.Fatalf("owner %+v, user data %q, settings %+v", vm.owner, vm.userData, vm.settings)
			}
			events := a.Board.Snapshot().Events
			if last := events[len(events)-1]; last.Text != "Replaced the host VM" {
				t.Fatalf("events = %+v", events)
			}
			if !a.machine.first.prepared || !a.machine.first.seedPending {
				t.Fatal("the replaced VM is prepared and its seed is removed once its host reports")
			}

			// The next start keeps the VM made for this enrolment.
			again := machineAgent(t, fake, vm)
			again.ConfigDir, again.StateDir = a.ConfigDir, a.StateDir
			if err := again.Start(context.Background()); err != nil {
				t.Fatal(err)
			}
			_ = again.firstVM().prepare(context.Background())
			if vm.seen() != "lockdown network inspect image recreate lockdown network inspect autostart" || fake.vmEnrolments != 1 {
				t.Fatalf("calls = %s, enrolments %d", vm.seen(), fake.vmEnrolments)
			}
		})
	}
}

// A VM never finished waits, as a missing one does, until its settings are chosen; a
// replacement that fails is tried again after PrepareRetry.
func TestAVMNeverFinishedWaitsForItsSettingsAndIsTriedAgain(t *testing.T) {
	defer func(previous time.Duration) { PrepareRetry = previous }(PrepareRetry)
	fake := &symphony{}
	vm := &fakeVM{exists: true, state: "Running", unfinished: true, fail: map[string]error{"recreate": errors.New("Remove-VM failed")}}
	a := machineAgent(t, fake, vm)
	a.machine.first.settings = nil
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	_ = a.firstVM().prepare(context.Background())
	if vm.seen() != "lockdown network inspect" || fake.vmEnrolments != 0 || a.machine.first.prepared {
		t.Fatalf("calls = %s, enrolments %d", vm.seen(), fake.vmEnrolments)
	}
	current := chosen
	a.firstVM().keepSettings(&channel.VMSettings{Current: &current})
	PrepareRetry = time.Hour
	_ = a.firstVM().prepare(context.Background())
	if !strings.HasSuffix(vm.seen(), "recreate") || a.machine.first.prepared || a.machine.first.lastError != "Remove-VM failed (try 1 in a row that failed; next try in 1h0m0s)" {
		t.Fatalf("calls = %s, error %q", vm.seen(), a.machine.first.lastError)
	}
}

// scriptedPowerShell is PowerShell faked as Hyper-V on a machine: it answers the inspection with the
// VM it holds, the network check with a network that exists, and keeps every script it was given.
type scriptedPowerShell struct {
	mu      sync.Mutex
	scripts []string
	vm      string
}

func (p *scriptedPowerShell) Run(_ context.Context, script string) (string, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.scripts = append(p.scripts, script)
	switch {
	case strings.Contains(script, "Get-VMSwitch"):
		return `{"switches":1,"address":true,"nat":true}`, nil
	case strings.HasPrefix(script, "$vm = Get-VM"):
		return p.vm, nil
	}
	return "", nil
}

func (p *scriptedPowerShell) all() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	return strings.Join(p.scripts, "\n---\n")
}

// Through Hyper-V's scripts: a machine finds a VM under the same name that was never finished, off and
// with no notes. Its agent enrols the host VM and
// recreates the VM, writing this enrolment into the new VM's notes.
func TestALeftoverHyperVVMIsRecreatedForThisEnrolment(t *testing.T) {
	fake := &symphony{}
	run := &scriptedPowerShell{vm: `{"exists":true,"state":"Off","heartbeat":"","guest_reachable":false,"cpu_cores":4,"memory_gb":8,"disk_gb":60,"notes":""}`}
	vm := hyperv.New(t.TempDir(), run)
	// The agent was ended while it made the VM.
	if err := os.WriteFile(filepath.Join(vm.Dir, vm.Name+".making"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	vm.Fetch = func(_ context.Context, _ hyperv.Image, path string) error {
		return os.WriteFile(path, []byte("qcow2"), 0o600)
	}
	a := machineAgent(t, fake, vm)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	_ = a.firstVM().prepare(context.Background())
	all := run.all()
	if fake.vmEnrolments != 1 || !strings.Contains(all, "Remove-VM -VM $_ -Force") ||
		!strings.Contains(all, "-Notes 'symphony-machine=hst_1 symphony-host=hst_vm'") || a.machine.first.lastError != "" {
		t.Fatalf("enrolments %d, error %q, scripts:\n%s", fake.vmEnrolments, a.machine.first.lastError, all)
	}

	// At the next start the VM's notes name this enrolment: it is kept.
	run.mu.Lock()
	run.scripts = nil
	run.vm = `{"exists":true,"state":"Running","notes":"symphony-machine=hst_1 symphony-host=hst_vm"}`
	run.mu.Unlock()
	_ = a.firstVM().prepare(context.Background())
	if all := run.all(); fake.vmEnrolments != 1 || strings.Contains(all, "Remove-VM") || !strings.Contains(all, "-AutomaticStartAction Start") {
		t.Fatalf("enrolments %d, scripts:\n%s", fake.vmEnrolments, all)
	}
}

// tryToRecreateQuickly has a recreate try every millisecond, for as long as within.
func tryToRecreateQuickly(t *testing.T, within time.Duration) {
	t.Helper()
	previousRetry, previousWithin := RecreateRetry, RecreateReadyWithin
	t.Cleanup(func() { RecreateRetry, RecreateReadyWithin = previousRetry, previousWithin })
	RecreateRetry, RecreateReadyWithin = time.Millisecond, within
}

// A recreate has what the new VM needs before it removes the old one, and tries for it for a while: a
// machine whose network cannot be read keeps its VM and says why; one that answers in time recreates.
func TestARecreateThatIsNotReadyLeavesTheVMAndIsTriedAgainWithinTheCommand(t *testing.T) {
	tryToRecreateQuickly(t, 50*time.Millisecond)
	for failing, want := range map[string]string{
		"network": "the host VM is kept, what a new one needs is not there: Hyper-V cannot answer",
		"image":   "Hyper-V cannot answer",
	} {
		vm := &fakeVM{exists: true, state: "Running", fail: map[string]error{failing: errors.New("Hyper-V cannot answer")}}
		a := machineAgent(t, &symphony{}, vm)
		if err := a.Start(context.Background()); err != nil {
			t.Fatal(err)
		}
		a.firstVM().change(context.Background(), "vm.recreate", "vms_1", "", channel.Settings{})
		if strings.Contains(vm.seen(), "recreate") || (failing == "network" && strings.Count(vm.seen(), "network") < 2) {
			t.Fatalf("%s: calls = %s", failing, vm.seen())
		}
		if last := a.machine.first.lastCommand; last.OK || last.Error != want || a.machine.first.failedCreations != 0 {
			t.Fatalf("%s: outcome %+v, failed creations %d", failing, last, a.machine.first.failedCreations)
		}
	}

	tryToRecreateQuickly(t, time.Minute)
	vm := &recoveringVM{fakeVM: fakeVM{exists: true, state: "Running"}, refusals: 2}
	a := machineAgent(t, &symphony{}, vm)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	a.firstVM().change(context.Background(), "vm.recreate", "vms_1", "", channel.Settings{})
	if vm.seen() != "inspect image recreate" || !a.machine.first.lastCommand.OK {
		t.Fatalf("calls = %s, outcome %+v", vm.seen(), a.machine.first.lastCommand)
	}
}

// The agent's stop ends a recreate's wait at once.
func TestTheAgentsStopEndsARecreatesWait(t *testing.T) {
	tryToRecreateQuickly(t, time.Hour)
	RecreateRetry = time.Hour
	vm := &fakeVM{exists: true, fail: map[string]error{"network": errors.New("Hyper-V cannot answer")}}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()
	if _, err := machineAgent(t, &symphony{}, vm).firstVM().readyToRecreate(ctx, "vms_1"); err == nil || strings.Contains(vm.seen(), "recreate") {
		t.Fatalf("%v, calls = %s", err, vm.seen())
	}
}

// recoveringVM refuses its network refusals times, then answers.
type recoveringVM struct {
	fakeVM
	refusals int
}

func (r *recoveringVM) EnsureNetwork(context.Context) error {
	if r.refusals > 0 {
		r.refusals--
		return errors.New("Hyper-V cannot answer")
	}
	return nil
}

// The VM's image is fetched before its enrolment is asked for, so the host's first boot is not
// timed while it downloads: an image that cannot be fetched asks for no enrolment, is reported and
// tried again. The enrolment names the platform the VM runs (a Mac's: macos), on a creation and on
// a recreate alike.
func TestTheImageIsFetchedBeforeTheEnrolmentWhichNamesTheVMsPlatform(t *testing.T) {
	defer func(previous time.Duration) { PrepareRetry = previous }(PrepareRetry)
	fake := &symphony{}
	vm := &fakeVM{platform: "macos", fail: map[string]error{"image": errors.New("tart pull: offline")}}
	a := machineAgent(t, fake, vm)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	PrepareRetry = 0
	_ = a.firstVM().prepare(context.Background())
	a.MachinePass(context.Background())
	if fake.vmEnrolments != 0 || strings.Contains(vm.seen(), "create") || !strings.Contains(fake.reports[len(fake.reports)-1].Error, "tart pull: offline") {
		t.Fatalf("calls = %s, enrolments %d, report %+v", vm.seen(), fake.vmEnrolments, fake.reports[len(fake.reports)-1])
	}

	vm.fail = nil
	_ = a.firstVM().prepare(context.Background())
	if fake.vmEnrolments != 1 || fake.vmPlatform != "macos" || !strings.HasSuffix(vm.seen(), "image create") {
		t.Fatalf("calls = %s, enrolments %d, platform %q", vm.seen(), fake.vmEnrolments, fake.vmPlatform)
	}

	vm.fail = map[string]error{"image": errors.New("tart pull: offline")}
	if err := a.firstVM().recreate(context.Background(), "vms_1"); err == nil || fake.vmEnrolments != 1 {
		t.Fatalf("err = %v, enrolments %d", err, fake.vmEnrolments)
	}
	vm.fail = nil
	fake.vmPlatform = ""
	if err := a.firstVM().recreate(context.Background(), "vms_1"); err != nil || fake.vmEnrolments != 2 || fake.vmPlatform != "macos" {
		t.Fatalf("err = %v, enrolments %d, platform %q", err, fake.vmEnrolments, fake.vmPlatform)
	}
}

// The report carries the guest's address as the driver says it: a Mac's VM has the one its NAT
// gave it.
func TestTheReportCarriesTheAddressTheDriverSays(t *testing.T) {
	fake := &symphony{}
	vm := &fakeVM{exists: true, owner: madeForThisMachine, state: "running", address: "192.168.64.7"}
	a := machineAgent(t, fake, vm)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	a.MachinePass(context.Background())
	if got := fake.reports[len(fake.reports)-1].HostVM.Address; got != "192.168.64.7" {
		t.Fatalf("address %q", got)
	}
}

// A Mac's image sets the least disk its VM has: the report carries it whether the VM is made or
// not, so Symphony never offers a smaller disk.
func TestTheReportCarriesTheImagesDisk(t *testing.T) {
	for _, vm := range []*fakeVM{{imageDisk: 120}, {exists: true, owner: madeForThisMachine, state: "Running", imageDisk: 120}} {
		fake := &symphony{}
		a := machineAgent(t, fake, vm)
		if err := a.Start(context.Background()); err != nil {
			t.Fatal(err)
		}
		a.MachinePass(context.Background())
		if got := fake.reports[len(fake.reports)-1].HostVM.ImageDiskGB; got != 120 {
			t.Fatalf("image disk %d (VM exists %v)", got, vm.exists)
		}
	}
}

// A disk with no VM is kept, and the error names it.
func TestAHostVMsDiskWithNoVMIsKept(t *testing.T) {
	fake := &symphony{}
	vm := &fakeVM{leftDisk: `C:\vm\symphony-host.vhdx`}
	a := machineAgent(t, fake, vm)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	_ = a.firstVM().prepare(context.Background())
	if fake.vmEnrolments != 0 || strings.Contains(vm.seen(), "create") || !strings.Contains(a.machine.first.lastError, `C:\vm\symphony-host.vhdx`) {
		t.Fatalf("calls = %s, error %q", vm.seen(), a.machine.first.lastError)
	}
}

// Symphony's yes is asked with the step the recreate is for, as the last thing before the VM goes; its no
// keeps the VM and is not asked again, and a command that names no step has none to ask.
func TestARecreateErasesOnlyOnSymphonysYes(t *testing.T) {
	tryToRecreateQuickly(t, time.Minute)
	fake := &symphony{keepVM: "symphony-host is kept: a newer step came."}
	vm := &fakeVM{exists: true, state: "Running", owner: madeForThisMachine}
	a := machineAgent(t, fake, vm)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	ask := func(body string) *manifest.HostVMCommand {
		_ = a.HandleVM(context.Background(), commands.Command{Type: "vm.recreate", Data: []byte(body)})
		a.machine.work.Wait()
		return a.machine.first.lastCommand
	}
	if last := ask(`{"step_id":"vms_1"}`); last.OK || last.StepID != "vms_1" || last.Error != fake.keepVM || strings.Join(fake.vmMakings, ",") != "recreate vms_1" {
		t.Fatalf("outcome %+v, asked %v", last, fake.vmMakings)
	}
	if last := ask(`{}`); last.OK || last.Error != channel.ErrNoYes.Error() || len(fake.vmMakings) != 1 {
		t.Fatalf("no step: outcome %+v, asked %v", last, fake.vmMakings)
	}
	// A Symphony from before the question answers any ask: that is no yes.
	fake.keepVM, fake.beforeTheQuestion = "", true
	if last := ask(`{"step_id":"vms_1"}`); last.OK || last.Error != channel.ErrNoYes.Error() || len(fake.vmMakings) != 2 {
		t.Fatalf("an older Symphony: outcome %+v, asked %v", last, fake.vmMakings)
	}
	if strings.Contains(vm.seen(), "recreate") {
		t.Fatalf("calls = %s", vm.seen())
	}
	fake.beforeTheQuestion = false
	if last := ask(`{"step_id":"vms_2"}`); !last.OK || last.StepID != "vms_2" || !strings.HasSuffix(vm.seen(), "image network recreate") {
		t.Fatalf("outcome %+v, calls = %s", last, vm.seen())
	}
}

// A VM that names its owner is whole, whatever the note says: this pairing's is kept without asking, and runs
// again if an erasing cut short stopped it; another pairing's is another pairing's.
func TestANoteLeftOnAWholeVMErasesNothing(t *testing.T) {
	old := hyperv.Owner{MachineID: "hst_old", HostID: "hst_site"}
	for name, c := range map[string]struct {
		state    string
		owner    hyperv.Owner
		calls    string
		reported string
	}{
		"its own":            {"Running", madeForThisMachine, "lockdown network inspect finished autostart", "Running"},
		"its own, stopped":   {"Off", madeForThisMachine, "lockdown network inspect finished autostart restart", "Running"},
		"an earlier pairing": {"Running", old, "lockdown network inspect finished", status.ForeignVM},
	} {
		fake := &symphony{}
		vm := &fakeVM{exists: true, state: c.state, owner: c.owner, unfinished: true}
		a := machineAgent(t, fake, vm)
		if err := a.Start(context.Background()); err != nil {
			t.Fatal(err)
		}
		_ = a.firstVM().prepare(context.Background())
		if vm.seen() != c.calls || fake.vmEnrolments != 0 || vm.unfinished {
			t.Fatalf("%s: calls = %s, enrolments %d", name, vm.seen(), fake.vmEnrolments)
		}
		vm.unfinished, vm.state = true, "Running"
		a.MachinePass(context.Background())
		a.machine.work.Wait()
		if got := fake.reports[len(fake.reports)-1].HostVM; got.State != c.reported || c.owner == old && got.OwnerHostID != "hst_site" {
			t.Fatalf("%s: reported %+v", name, got)
		}
	}
}

// One begun that names no one is replaced only with Symphony's yes.
func TestAVMNeverFinishedIsKeptWithoutSymphonysYes(t *testing.T) {
	for name, fake := range map[string]*symphony{"no": {keepVM: "symphony-host is kept."}, "an older Symphony": {beforeTheQuestion: true}} {
		vm := &fakeVM{exists: true, state: "Running", unfinished: true}
		a := machineAgent(t, fake, vm)
		if err := a.Start(context.Background()); err != nil {
			t.Fatal(err)
		}
		_ = a.firstVM().prepare(context.Background())
		if strings.Contains(vm.seen(), "recreate") || a.machine.first.prepared || strings.Join(fake.vmMakings, ",") != "replace" {
			t.Fatalf("%s: calls = %s, asked %v", name, vm.seen(), fake.vmMakings)
		}
	}
}

// The machine says which hardware it is with every report, once it could be read.
func TestAReportSaysWhichHardwareTheMachineIs(t *testing.T) {
	fake := &symphony{}
	vm := &fakeVM{exists: true, state: "Running", owner: madeForThisMachine, hardwareErr: errors.New("WMI is busy")}
	a := machineAgent(t, fake, vm)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	a.MachinePass(context.Background())
	vm.hardware, vm.hardwareErr = "board-1", nil
	a.MachinePass(context.Background())
	vm.hardware = "read again"
	a.MachinePass(context.Background())
	var said []string
	for _, report := range fake.reports {
		said = append(said, report.HardwareID)
	}
	if strings.Join(said, ",") != ",board-1,board-1" {
		t.Fatalf("said %q", said)
	}
}

// A machine paired again finds the VM its earlier pairing made: it reports whose it is, and once Symphony
// says that host is this machine's, the VM is given to this pairing, nothing on it touched.
func TestTheVMOfAnEarlierPairingIsAdopted(t *testing.T) {
	fake := &symphony{}
	vm := &fakeVM{exists: true, state: "Running", owner: hyperv.Owner{MachineID: "hst_old", HostID: "hst_site"}}
	a := machineAgent(t, fake, vm)
	ctx := context.Background()
	if err := a.Start(ctx); err != nil {
		t.Fatal(err)
	}
	a.MachinePass(ctx)
	if got := fake.reports[len(fake.reports)-1].HostVM; got.OwnerMachineID != "hst_old" || got.OwnerHostID != "hst_site" {
		t.Fatalf("host VM = %+v", got)
	}
	fake.hostVM = `{"host_id":"hst_other","name":"symphony-host","status":"Silent","slots_used":0}`
	a.MachinePass(ctx)
	if vm.owner.MachineID != "hst_old" {
		t.Fatalf("another host's VM was taken: %+v", vm.owner)
	}
	fake.hostVM = `{"host_id":"hst_site","name":"symphony-host","status":"Live","slots_used":0}`
	a.MachinePass(ctx)
	_ = a.firstVM().prepare(ctx)
	if vm.owner != (hyperv.Owner{MachineID: "hst_1", HostID: "hst_site"}) || !a.machine.first.prepared || strings.Contains(vm.seen(), "create") {
		t.Fatalf("owner %+v, calls = %s", vm.owner, vm.seen())
	}
}
