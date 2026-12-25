package agent

import (
	"context"
	"errors"
	"fmt"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/hostvm"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/status"
)

// fakeFleet holds the VMs beside a machine's first, by name; made are those its folders list at the start.
type fakeFleet struct {
	vms    map[string]*fakeVM
	made   []string
	err    error
	opened []string
}

func (f *fakeFleet) List() ([]string, error) { return f.made, f.err }
func (f *fakeFleet) Open(name, address string) (hostvm.VM, error) {
	f.opened = append(f.opened, strings.TrimSpace(name+" "+address))
	vm, ok := f.vms[name]
	if !ok {
		return nil, fmt.Errorf("%s can't be opened", name)
	}
	return vm, nil
}

var madeAsAndroid = hostvm.Owner{MachineID: "hst_1", HostID: "hst_android"}

// machineWithTwoVMs is a started machine's agent whose first VM and one called android are made.
func machineWithTwoVMs(t *testing.T, fake *symphony) (a *Agent, first, android *fakeVM) {
	t.Helper()
	first = &fakeVM{exists: true, owner: madeForThisMachine, state: "Running", settings: hostvm.Settings(chosen)}
	android = &fakeVM{exists: true, owner: madeAsAndroid, state: "Running", settings: hostvm.Settings(chosen)}
	a = machineAgent(t, fake, first)
	a.Fleet = &fakeFleet{vms: map[string]*fakeVM{"android": android}, made: []string{"android"}}
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	a.openKnownVMs()
	return a, first, android
}

func send(t *testing.T, a *Agent, kind, data string) error {
	t.Helper()
	err := a.HandleVM(context.Background(), commands.Command{Type: kind, Data: []byte(data)})
	a.machine.work.Wait()
	return err
}

// changes are the calls that did something to a VM.
func changes(vm *fakeVM) string {
	var found []string
	for _, call := range strings.Fields(vm.seen()) {
		switch call {
		case "restart", "stop", "start", "reconfigure", "recreate", "create", "owner", "delete":
			found = append(found, call)
		}
	}
	return strings.Join(found, " ")
}

func TestCommandForOneVMLeavesTheOther(t *testing.T) {
	const size = `,"cpu_cores":2,"memory_gb":4,"disk_gb":60`
	for _, c := range []struct{ kind, data, first, android string }{
		{"vm.restart", `"host_id":"hst_vm","name":"symphony-host"`, "restart", ""},
		{"vm.restart", `"host_id":"hst_vm"`, "restart", ""},
		{"named_vm.restart", `"host_id":"hst_android","name":"android"`, "", "restart"},
		{"named_vm.recreate", `"host_id":"hst_android","name":"android","step_id":"vms_1"`, "", "recreate"},
		{"vm.recreate", `"host_id":"hst_vm","name":"symphony-host","step_id":"vms_1"`, "recreate", ""},
		{"named_vm.reconfigure", `"host_id":"hst_android","name":"android"` + size, "", "reconfigure"},
		{"named_vm.stop", `"host_id":"hst_android","name":"android","step_id":"vms_1"`, "", "stop"},
		{"vm.stop", `"host_id":"hst_vm","name":"symphony-host","step_id":"vms_1"`, "stop", ""},
	} {
		fake := &symphony{}
		a, first, android := machineWithTwoVMs(t, fake)
		current := chosen
		a.knownVM("android").keepSettings(&channel.VMSettings{Current: &current})
		if err := send(t, a, c.kind, "{"+c.data+"}"); err != nil {
			t.Fatalf("%s {%s}: %v", c.kind, c.data, err)
		}
		if changes(first) != c.first || changes(android) != c.android {
			t.Fatalf("%s {%s}: first %q, android %q", c.kind, c.data, changes(first), changes(android))
		}
		a.MachinePass(context.Background())
		a.machine.work.Wait()
		report := fake.reports[len(fake.reports)-1]
		outcomes := []*manifest.HostVMCommand{(*report.HostVMs)[0].LastCommand, (*report.HostVMs)[1].LastCommand}
		told, silent := 0, 1
		if c.android != "" {
			told, silent = 1, 0
		}
		if outcomes[silent] != nil || outcomes[told] == nil || !outcomes[told].OK || outcomes[told].Type != strings.TrimPrefix(c.kind, "named_") {
			t.Fatalf("%s {%s}: outcomes %+v %+v", c.kind, c.data, outcomes[0], outcomes[1])
		}
	}
}

// What asks for a VM the machine does not have, or for another host's, changes none.
func TestACommandForNoVMOfTheMachineIsDeclined(t *testing.T) {
	for _, data := range []string{
		`{"host_id":"hst_gone"}`,
		`{"host_id":"hst_gone","name":"ios"}`,
		`{"host_id":"hst_gone","name":"android"}`,
		`{"host_id":"hst_gone","name":"symphony-host"}`,
		`{"name":"ios"}`,
		`{`,
	} {
		a, first, android := machineWithTwoVMs(t, &symphony{})
		for _, kind := range []string{"vm.restart", "named_vm.restart", "vm.recreate", "named_vm.stop"} {
			var declined *commands.Declined
			if err := send(t, a, kind, data); !errors.As(err, &declined) || changes(first)+changes(android) != "" {
				t.Fatalf("%s %s: %v, first %q, android %q", kind, data, err, changes(first), changes(android))
			}
		}
	}
}

func TestCommandWithoutHostIDNeedsExactlyOneVM(t *testing.T) {
	a, first, android := machineWithTwoVMs(t, &symphony{})
	var declined *commands.Declined
	if err := send(t, a, "vm.restart", `{"reason":"silent"}`); !errors.As(err, &declined) || changes(first)+changes(android) != "" {
		t.Fatalf("%v, first %q, android %q", err, changes(first), changes(android))
	}

	only := &fakeVM{exists: true, owner: madeForThisMachine, state: "Running"}
	alone := machineAgent(t, &symphony{}, only)
	if err := alone.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	if err := send(t, alone, "vm.restart", `{"reason":"silent"}`); err != nil || changes(only) != "restart" {
		t.Fatalf("%v, %q", err, changes(only))
	}
	// A command for another VM is never done to the one there is.
	if err := send(t, alone, "named_vm.restart", `{"host_id":"hst_android"}`); !errors.As(err, &declined) || changes(only) != "restart" {
		t.Fatalf("%v, %q", err, changes(only))
	}
}

func TestAMachineReportsAndPreparesEachOfItsVMs(t *testing.T) {
	fake := &symphony{}
	a, first, android := machineWithTwoVMs(t, fake)
	android.state, android.address, android.fail = "Off", "192.168.231.11", map[string]error{"autostart": errors.New("Set-VM failed")}
	a.MachinePass(context.Background())
	a.machine.work.Wait()
	a.MachinePass(context.Background())
	report := fake.reports[len(fake.reports)-1]
	if len(*report.HostVMs) != 2 || !reflect.DeepEqual(*report.HostVM, (*report.HostVMs)[0]) || (*report.HostVMs)[0].HostID != "hst_vm" || (*report.HostVMs)[0].Name != "symphony-host" {
		t.Fatalf("report = %+v, host VM %+v", report, report.HostVM)
	}
	if got := (*report.HostVMs)[1]; got.HostID != "hst_android" || got.Name != "android" || got.State != "Off" || got.Address != "192.168.231.11" {
		t.Fatalf("android = %+v", got)
	}
	if report.Error != "android: Set-VM failed" || strings.Count(first.seen(), "autostart") != 1 || strings.Count(android.seen(), "autostart") != 1 {
		t.Fatalf("error %q, first %q, android %q", report.Error, first.seen(), android.seen())
	}
	if other := a.Board.Snapshot().OtherVMs; len(other) != 1 || other[0].Name != "android" || other[0].VM.State != "Off" || a.Board.Snapshot().VM.State != "Running" {
		t.Fatalf("board = %+v", other)
	}
}

// A VM Symphony says the machine has is made once, for its own host and with its own settings.
func TestAVMOfSymphonysAnswerIsOpenedAndMade(t *testing.T) {
	fake := &symphony{hostVMs: `[{"host_id":"hst_vm","name":"symphony-host","vm_settings":null},
		{"host_id":"hst_android","name":"android","address":"192.168.231.11","last_reported_at":null,"vm_settings":{"current":{"cpu_cores":4,"memory_gb":4,"disk_gb":100}}},
		{"host_id":"hst_odd","name":"odd"}]`}
	first := &fakeVM{exists: true, owner: madeForThisMachine, state: "Running"}
	android := &fakeVM{}
	fleet := &fakeFleet{vms: map[string]*fakeVM{"android": android}}
	a := machineAgent(t, fake, first)
	a.Fleet = fleet
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	for range 3 {
		a.MachinePass(context.Background())
		a.machine.work.Wait()
	}
	if changes(android) != "create" || android.owner != madeAsAndroid || android.settings != (hostvm.Settings{CPUCores: 4, MemoryGB: 4, DiskGB: 100}) || android.userData != "#for android" {
		t.Fatalf("android %q, %+v", android.seen(), android)
	}
	if changes(first) != "" || fmt.Sprint(fake.enrolledVMs) != "[android hst_android]" || fleet.opened[0] != "android 192.168.231.11" {
		t.Fatalf("first %q, enrolled %v, opened %v", first.seen(), fake.enrolledVMs, fleet.opened)
	}

	// One that can't be opened is reported as a making that failed, with why, so Symphony's row does not read "Making VM"
	// for ever.
	odd := reportedVM(fake, "odd")
	if odd == nil || odd.HostID != "hst_odd" || odd.State != "Missing" || odd.LastCommand == nil ||
		*odd.LastCommand != (manifest.HostVMCommand{Type: "vm.create", Error: "odd can't be opened"}) {
		t.Fatalf("odd = %+v", odd)
	}
	if said := fake.reports[len(fake.reports)-1].Error; !strings.Contains(said, "odd can't be opened") {
		t.Fatalf("error = %q", said)
	}
	fake.mu.Lock()
	fake.hostVMs = strings.Replace(fake.hostVMs, `"odd"`, `"gone"`, 1)
	fake.mu.Unlock()
	for range 2 {
		a.MachinePass(context.Background())
	}
	if gone := reportedVM(fake, "odd"); gone != nil {
		t.Fatalf("one Symphony no longer asks for is reported: %+v", gone)
	}
	fake.mu.Lock()
	fake.hostVMs = strings.Replace(fake.hostVMs, `"gone"`, `"odd"`, 1)
	fake.mu.Unlock()
	a.MachinePass(context.Background())
	fleet.vms["odd"] = &fakeVM{}
	for range 2 {
		a.MachinePass(context.Background())
		a.machine.work.Wait()
	}
	if odd := reportedVM(fake, "odd"); odd == nil || odd.LastCommand != nil && !odd.LastCommand.OK {
		t.Fatalf("odd = %+v", odd)
	}
}

// reportedVM is what the last report said of the VM called name; nil when it named none.
func reportedVM(fake *symphony, name string) *manifest.HostVM {
	fake.mu.Lock()
	defer fake.mu.Unlock()
	last := fake.reports[len(fake.reports)-1]
	for i, vm := range *last.HostVMs {
		if vm.Name == name {
			return &(*last.HostVMs)[i]
		}
	}
	return nil
}

func TestVMCreateMakesTheVMItNames(t *testing.T) {
	const create = `{"host_id":"hst_android","name":"android","address":"192.168.231.11","size":{"cpu_cores":4,"memory_gb":4,"disk_gb":100},"step_id":"vms_1"}`
	a, first, android := machineWithTwoVMs(t, &symphony{})
	android.exists = false
	if err := send(t, a, "named_vm.create", create); err != nil || changes(first) != "" || changes(android) != "create" || android.settings.DiskGB != 100 {
		t.Fatalf("%v, first %q, android %q %+v", err, changes(first), changes(android), android.settings)
	}
	// Sent again, the VM there is stays.
	if err := send(t, a, "named_vm.create", create); err != nil || changes(android) != "create" {
		t.Fatalf("%v, android %q", err, changes(android))
	}
	for _, refused := range []string{
		strings.Replace(create, "hst_android", "hst_other", 1),
		strings.Replace(create, `"name":"android"`, `"name":"unknown"`, 1),
		`{"host_id":"hst_android","name":"android"}`,
	} {
		var declined *commands.Declined
		if err := send(t, a, "named_vm.create", refused); !errors.As(err, &declined) || changes(android) != "create" {
			t.Fatalf("%s: %v, android %q", refused, err, changes(android))
		}
	}
	a.Fleet = nil
	if _, err := a.openVM("ios", "", ""); err == nil {
		t.Fatal("a machine that keeps no other VM opened one")
	}
}

// A VM a person stopped is left as it is by the agent's start and by every pass, until they start it.
func TestAStoppedVMStaysStopped(t *testing.T) {
	fake := &symphony{}
	a, first, android := machineWithTwoVMs(t, fake)
	const named = `{"host_id":"hst_android","name":"android","step_id":"vms_1"}`
	for range 2 {
		if err := send(t, a, "named_vm.stop", named); err != nil {
			t.Fatal(err)
		}
	}
	a.MachinePass(context.Background())
	a.machine.work.Wait()
	a.MachinePass(context.Background())
	if changes(android) != "stop" || strings.Contains(android.seen(), "autostart") || changes(first) != "" {
		t.Fatalf("android %q, first %q", android.seen(), first.seen())
	}
	if got := (*fake.reports[len(fake.reports)-1].HostVMs)[1]; !got.Stopped || got.State != "Off" {
		t.Fatalf("android = %+v", got)
	}
	for kind, data := range map[string]string{"named_vm.recreate": named, "named_vm.reconfigure": `{"host_id":"hst_android","name":"android","cpu_cores":2,"memory_gb":4,"disk_gb":60}`} {
		if err := send(t, a, kind, data); err != nil || changes(android) != "stop" {
			t.Fatalf("%s: %v, android %q", kind, err, changes(android))
		}
		if outcome := a.knownVM("android").lastCommand; outcome.OK || outcome.Error != errStopped.Error() {
			t.Fatalf("%s: %+v", kind, outcome)
		}
	}
	for range 2 {
		if err := send(t, a, "named_vm.start", named); err != nil || changes(android) != "stop start" {
			t.Fatalf("%v, android %q", err, changes(android))
		}
	}
	// A restart of one Symphony does not hold stopped starts it.
	android.state, android.stopped = "Off", true
	if err := send(t, a, "named_vm.restart", named); err != nil || changes(android) != "stop start start" {
		t.Fatalf("%v, android %q", err, changes(android))
	}
	// A restart asked before a person's stop that was carried out first leaves it stopped.
	vm := a.knownVM("android")
	vm.changing.Lock()
	if err := a.HandleVM(context.Background(), commands.Command{Type: "named_vm.restart", Data: []byte(named)}); err != nil {
		t.Fatal(err)
	}
	a.machine.mu.Lock()
	vm.stoppedAt = time.Now().Add(time.Second)
	a.machine.mu.Unlock()
	vm.changing.Unlock()
	a.machine.work.Wait()
	if outcome := vm.lastCommand; outcome.OK || outcome.Error != errStopped.Error() || changes(android) != "stop start start" {
		t.Fatalf("%+v, android %q", outcome, changes(android))
	}
	// Someone started it on the machine itself: it is not stopped any more.
	android.stopped = true
	a.MachinePass(context.Background())
	a.MachinePass(context.Background())
	a.machine.work.Wait()
	if changes(android) != "stop start start start" || android.stopped {
		t.Fatalf("android %q", changes(android))
	}
}

func TestAStoppedVMThatIsGoneIsMadeOnlyOnceStarted(t *testing.T) {
	a, _, android := machineWithTwoVMs(t, &symphony{})
	current := chosen
	a.knownVM("android").keepSettings(&channel.VMSettings{Current: &current})
	android.exists, android.stopped = false, true
	a.MachinePass(context.Background())
	a.machine.work.Wait()
	if changes(android) != "" {
		t.Fatalf("android %q", changes(android))
	}
	if err := send(t, a, "named_vm.stop", `{"host_id":"hst_android","name":"android"}`); err != nil || a.knownVM("android").lastCommand.OK {
		t.Fatalf("a VM that is gone was stopped: %v", err)
	}
	if err := send(t, a, "named_vm.start", `{"host_id":"hst_android","name":"android"}`); err != nil || changes(android) != "create" {
		t.Fatalf("%v, android %q", err, changes(android))
	}
	android.fail = map[string]error{"inspect": errors.New("tart does not answer")}
	for _, kind := range []string{"named_vm.stop", "named_vm.start"} {
		if err := send(t, a, kind, `{"name":"android"}`); err != nil || a.knownVM("android").lastCommand.OK || changes(android) != "create" {
			t.Fatalf("%s: %v, android %q", kind, err, changes(android))
		}
	}
}

// An update waits for no VM's change and lets none begin; one it can't have leaves every other free.
func TestAnUpdateHoldsEveryVM(t *testing.T) {
	a, _, _ := machineWithTwoVMs(t, &symphony{})
	a.runs.Restore(context.Background())
	android := a.knownVM("android")
	android.changing.Lock()
	var declined *commands.Declined
	if err := a.holdMachineForUpdate(context.Background(), nil); !errors.As(err, &declined) || !strings.Contains(err.Error(), "android") {
		t.Fatalf("err = %v", err)
	}
	if !a.firstVM().changing.TryLock() {
		t.Fatal("the first VM stayed held")
	}
	a.firstVM().changing.Unlock()
	android.changing.Unlock()
	if err := a.holdMachineForUpdate(context.Background(), nil); err != nil {
		t.Fatal(err)
	}
	a.Fleet.(*fakeFleet).vms["ios"] = &fakeVM{}
	if _, err := a.openVM("ios", "", ""); !errors.Is(err, errUpdating) {
		t.Fatalf("err = %v", err)
	}
	a.releaseMachine()
	if !android.changing.TryLock() {
		t.Fatal("android stayed held")
	}
	if _, err := a.openVM("ios", "", ""); err != nil {
		t.Fatal(err)
	}
}

// The VMs the machine can't list or open are said, and the first one is kept all the same.
func TestAFleetThatCannotBeReadIsOnTheBoard(t *testing.T) {
	first := &fakeVM{exists: true, owner: madeForThisMachine, state: "Running"}
	a := machineAgent(t, &symphony{}, first)
	a.Fleet = &fakeFleet{err: errors.New("no such folder")}
	a.openKnownVMs()
	a.Fleet = &fakeFleet{made: []string{"odd"}}
	a.openKnownVMs()
	events := a.Board.Snapshot().Events
	if len(events) != 2 || events[0].Text != "no such folder" || events[1].Text != "odd can't be opened" || len(a.vms()) != 1 {
		t.Fatalf("events = %+v", events)
	}
}

func TestTheTrayNamesTheVMThatIsNotWell(t *testing.T) {
	a, _, _ := machineWithTwoVMs(t, &symphony{})
	a.MachinePass(context.Background())
	a.machine.work.Wait()
	a.knownVM("android").doing("Stopping VM")
	if light, line := status.Summary(a.Board.Snapshot()); light != status.Amber || line != "android: Stopping VM" {
		t.Fatalf("tray = %s %q", light, line)
	}
	a.knownVM("android").doing("")
	a.Board.HeardOfOtherVM("android", &status.HostVM{Status: "Stopped by Pat"})
	if light, line := status.Summary(a.Board.Snapshot()); light != status.Amber || line != "android: Stopped by Pat" {
		t.Fatalf("tray = %s %q", light, line)
	}
	a.Board.HeardOfOtherVM("android", &status.HostVM{SlotsUsed: 2})
	if light, line := status.Summary(a.Board.Snapshot()); light != status.Green || line != "Host up · 2 runs" {
		t.Fatalf("tray = %s %q", light, line)
	}
}

func TestAVMMadeByHandIsLeftAlone(t *testing.T) {
	a, _, android := machineWithTwoVMs(t, &symphony{})
	android.owner = hostvm.Owner{}
	for _, kind := range []string{"named_vm.restart", "named_vm.stop", "named_vm.start", "named_vm.recreate", "named_vm.reconfigure"} {
		if err := send(t, a, kind, `{"host_id":"hst_android","name":"android","step_id":"vms_1"}`); err != nil || changes(android) != "" {
			t.Fatalf("%s: %v, android %q", kind, err, changes(android))
		}
		if outcome := a.knownVM("android").lastCommand; outcome.OK || outcome.Error != errMadeByHand.Error() {
			t.Fatalf("%s: %+v", kind, outcome)
		}
	}
}

// Commands for one VM are carried out in the order Symphony sent them: a stop sent right after a start leaves it stopped,
// and a start right after a stop leaves it running.
func TestAVMsCommandsAreCarriedOutInTheOrderTheyCame(t *testing.T) {
	a, _, android := machineWithTwoVMs(t, &symphony{})
	vm := a.knownVM("android")
	const named = `{"host_id":"hst_android","name":"android"}`
	for round := range 40 {
		order := []string{"named_vm.start", "named_vm.stop"}
		if round%2 == 1 {
			order = []string{"named_vm.stop", "named_vm.start"}
		}
		vm.changing.Lock()
		for _, kind := range order {
			if err := a.HandleVM(context.Background(), commands.Command{Type: kind, Data: []byte(named)}); err != nil {
				t.Fatal(err)
			}
		}
		// Each command waits its turn while another change holds the VM.
		time.Sleep(time.Millisecond)
		vm.changing.Unlock()
		a.machine.work.Wait()
		android.mu.Lock()
		stopped := android.stopped
		android.mu.Unlock()
		if wantStopped := order[1] == "named_vm.stop"; stopped != wantStopped {
			t.Fatalf("round %d, %v: stopped = %v", round, order, stopped)
		}
	}
}
