package agent

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/hostvm"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/state"
	"github.com/tonypine/symphony/host_agent/internal/status"
)

const (
	deleteFirst   = `{"host_id":"hst_vm","name":"symphony-host","step_id":"vms_7","reason":"Tony deleted it."}`
	deleteAndroid = `{"host_id":"hst_android","name":"android","step_id":"vms_8","reason":"Tony deleted it."}`
	bothNamed     = `[{"host_id":"hst_vm","name":"symphony-host","deleting":true},{"host_id":"hst_android","name":"android","address":"192.168.231.11","deleting":true}]`
)

// answers has Symphony answer the reports from now on with hostVMs, and says more of the machine.
func (s *symphony) answers(hostVMs, more string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.answer = `{"host_vms":` + hostVMs + more + `}`
}

// agentStartedAgain is the machine's next agent, on what a kept: its first VM is first, and others are beside it.
func agentStartedAgain(t *testing.T, fake *symphony, a *Agent, first *fakeVM, others map[string]*fakeVM, made ...string) *Agent {
	t.Helper()
	next := machineAgent(t, fake, first)
	next.ConfigDir, next.StateDir = a.ConfigDir, a.StateDir
	next.Fleet = &fakeFleet{vms: others, made: made}
	return next
}

// passes runs the machine's agent until it reported count times more, and ends it.
func passes(t *testing.T, fake *symphony, a *Agent, count int32) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	until := fake.reported.Load() + count
	go func() { done <- a.RunMachine(ctx) }()
	eventually(t, "the agent reports", func() bool { return fake.reported.Load() >= until })
	cancel()
	if err := <-done; err != nil {
		t.Fatal(err)
	}
}

// A first VM a person deleted stays gone: through the passes, the agent's next start, a Symphony that still says its
// settings, and a report's answer that names it. Symphony hears that it is gone until it names it no more, and that the
// machine's first VM was deleted for ever.
func TestADeletedFirstVMStaysGone(t *testing.T) {
	fake := &symphony{}
	fake.answers(bothNamed, "")
	a, first, android := machineWithTwoVMs(t, fake)
	if err := send(t, a, "vm.delete", deleteFirst); err != nil || changes(first) != "delete" || changes(android) != "" {
		t.Fatalf("%v, first %q, android %q", err, changes(first), changes(android))
	}
	a.MachinePass(context.Background())
	report := fake.lastReport()
	gone := reportedVM(fake, "symphony-host")
	if report.HostVM != nil || !report.FirstVMDeleted || !report.DeletesVMs || len(*report.HostVMs) != 2 || gone == nil || !gone.Deleted || gone.HostID != "hst_vm" ||
		gone.LastCommand == nil || *gone.LastCommand != (manifest.HostVMCommand{Type: "vm.delete", OK: true, StepID: "vms_7"}) {
		t.Fatalf("report %+v, the first VM %+v", report, gone)
	}
	if light, line := status.Summary(a.Board.Snapshot()); light != status.Green || line != "Host up · 0 runs" {
		t.Fatalf("the tray says %s %q", light, line)
	}

	// Sent again, it is done.
	if err := send(t, a, "vm.delete", deleteFirst); err != nil || changes(first) != "delete" {
		t.Fatalf("%v, first %q", err, changes(first))
	}
	// Anything else for it finds no VM.
	for _, kind := range []string{"vm.create", "vm.start", "vm.recreate", "vm.restart"} {
		body := strings.Replace(deleteFirst, "}", `,"size":{"cpu_cores":4,"memory_gb":8,"disk_gb":60}}`, 1)
		if err := send(t, a, kind, body); !declined(err) || changes(first) != "delete" {
			t.Fatalf("%s: %v, first %q", kind, err, changes(first))
		}
	}

	// The next agent, while Symphony still names the VM: it says so again, and makes none.
	settings := `,"vm_settings":{"current":{"cpu_cores":4,"memory_gb":8,"disk_gb":60}}`
	fake.answers(bothNamed, settings)
	nextFirst := &fakeVM{}
	next := agentStartedAgain(t, fake, a, nextFirst, map[string]*fakeVM{"android": android}, "android")
	passes(t, fake, next, 3)
	if gone := reportedVM(fake, "symphony-host"); gone == nil || !gone.Deleted || changes(nextFirst) != "" {
		t.Fatalf("%+v, first %q", gone, nextFirst.seen())
	}

	// And the one after, once Symphony has it no more.
	fake.answers(`[]`, `,"first_vm_deleted":true`+settings)
	next = agentStartedAgain(t, fake, a, nextFirst, nil)
	passes(t, fake, next, 3)
	next = agentStartedAgain(t, fake, a, nextFirst, nil)
	passes(t, fake, next, 3)
	report = fake.lastReport()
	if report.HostVMs == nil || len(*report.HostVMs) != 0 || report.HostVM != nil || !report.FirstVMDeleted || nextFirst.seen() != "" {
		t.Fatalf("report %+v, first %q", report, nextFirst.seen())
	}
	if snapshot := next.Board.Snapshot(); !snapshot.FirstVMDeleted || snapshot.VM.Exists {
		t.Fatalf("the page says %+v", snapshot)
	}
}

// Another VM is forgotten once Symphony names it no more; its name is free for one a person adds, and only then made.
func TestADeletedVMIsMadeAgainOnlyAsAnotherHosts(t *testing.T) {
	fake := &symphony{}
	fake.answers(bothNamed, "")
	a, first, android := machineWithTwoVMs(t, fake)
	if err := send(t, a, "named_vm.delete", deleteAndroid); err != nil || changes(android) != "delete" || changes(first) != "" {
		t.Fatalf("%v, first %q, android %q", err, changes(first), changes(android))
	}
	// An answer from before Symphony heard of the deletion, as one that does not know it was asked.
	fake.answers(strings.ReplaceAll(bothNamed, `,"deleting":true`, `,"vm_settings":{"current":{"cpu_cores":4,"memory_gb":4,"disk_gb":100}}`), "")
	for range 3 {
		a.MachinePass(context.Background())
		a.machine.work.Wait()
	}
	if gone := reportedVM(fake, "android"); gone == nil || !gone.Deleted || changes(android) != "delete" || len(a.Board.Snapshot().OtherVMs) != 0 {
		t.Fatalf("%+v, android %q, page %+v", gone, changes(android), a.Board.Snapshot().OtherVMs)
	}
	create := `{"host_id":"hst_android","name":"android","address":"192.168.231.11","size":{"cpu_cores":4,"memory_gb":4,"disk_gb":100},"step_id":"vms_1"}`
	if err := send(t, a, "named_vm.create", create); !declined(err) || changes(android) != "delete" {
		t.Fatalf("%v, android %q", err, changes(android))
	}
	if err := send(t, a, "named_vm.create", strings.Replace(create, "hst_android", "hst_added", 1)); err != nil {
		t.Fatal(err)
	}
	if a.knownVM("android") == nil || changes(android) != "delete create" {
		t.Fatalf("android %q", changes(android))
	}
	if kept, _ := a.deletedVMs().All(); len(kept) != 0 {
		t.Fatalf("kept %+v", kept)
	}
}

func TestADeletedVMIsForgottenOnceSymphonyNamesItNoMore(t *testing.T) {
	fake := &symphony{}
	fake.answers(`[]`, "")
	a, _, _ := machineWithTwoVMs(t, fake)
	if err := send(t, a, "named_vm.delete", deleteAndroid); err != nil {
		t.Fatal(err)
	}
	a.MachinePass(context.Background())
	if reportedVM(fake, "android") == nil {
		t.Fatal("Symphony was not told")
	}
	a.MachinePass(context.Background())
	if kept, err := a.deletedVMs().All(); reportedVM(fake, "android") != nil || len(kept) != 0 || err != nil {
		t.Fatalf("kept %+v, %v", kept, err)
	}
}

// A failed deletion is reported in the machine's words, the VM is left off every other change, and it can be asked again.
func TestAFailedDeletionIsReportedAndCanBeAskedAgain(t *testing.T) {
	fake := &symphony{}
	fake.answers(bothNamed, "")
	a, first, _ := machineWithTwoVMs(t, fake)
	first.fail = map[string]error{"delete": errors.New("deleting the host VM: the disk is in use")}
	if err := send(t, a, "vm.delete", deleteFirst); err != nil {
		t.Fatal(err)
	}
	a.MachinePass(context.Background())
	a.machine.work.Wait()
	failed := reportedVM(fake, "symphony-host")
	if failed == nil || failed.Deleted || failed.Deleting || failed.LastCommand == nil ||
		*failed.LastCommand != (manifest.HostVMCommand{Type: "vm.delete", StepID: "vms_7", Error: "deleting the host VM: the disk is in use"}) || fake.lastReport().FirstVMDeleted {
		t.Fatalf("reported %+v, %+v", failed, failed.LastCommand)
	}
	if err := send(t, a, "vm.restart", `{"host_id":"hst_vm"}`); err != nil || changes(first) != "delete" {
		t.Fatalf("%v, first %q", err, changes(first))
	}
	a.MachinePass(context.Background())
	if refused := reportedVM(fake, "symphony-host").LastCommand; refused == nil || refused.Type != "vm.restart" || refused.Error != errDeletedVM.Error() {
		t.Fatalf("reported %+v", refused)
	}
	first.fail = nil
	if err := send(t, a, "vm.delete", strings.Replace(deleteFirst, "vms_7", "vms_9", 1)); err != nil {
		t.Fatal(err)
	}
	a.MachinePass(context.Background())
	if gone := reportedVM(fake, "symphony-host"); gone == nil || !gone.Deleted || gone.LastCommand.StepID != "vms_9" {
		t.Fatalf("reported %+v", gone)
	}
}

// A deletion ends what the agent does to the VM, is reported while it goes on, and is carried on by the next agent.
func TestADeletionCutShortIsCarriedOnAtTheNextStart(t *testing.T) {
	fake := &symphony{}
	fake.answers(bothNamed, "")
	a, first, android := machineWithTwoVMs(t, fake)
	first.holdDelete = make(chan struct{})
	ctx, stop := context.WithCancel(context.Background())
	if err := a.HandleVM(ctx, commands.Command{Type: "vm.delete", Data: []byte(deleteFirst)}); err != nil {
		t.Fatal(err)
	}
	a.MachinePass(context.Background())
	if going := reportedVM(fake, "symphony-host"); going == nil || !going.Deleting || going.Deleted {
		t.Fatalf("reported %+v", going)
	}
	stop()
	a.machine.work.Wait()
	if !first.exists {
		t.Fatal("it was deleted")
	}
	first.holdDelete = nil
	next := agentStartedAgain(t, fake, a, first, map[string]*fakeVM{"android": android}, "android")
	passes(t, fake, next, 3)
	if gone := reportedVM(fake, "symphony-host"); gone == nil || !gone.Deleted || changes(first) != "delete" {
		t.Fatalf("reported %+v, first %q", gone, changes(first))
	}
}

func TestADeletionEndsTheVMsMaking(t *testing.T) {
	fake := &symphony{}
	first := &fakeVM{}
	a := machineAgent(t, fake, first)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	making, release := make(chan struct{}), make(chan struct{})
	first.provisioning = func() { close(making); <-release }
	vm := a.firstVM()
	vm.changing.Lock()
	vm.prepareBeside(context.Background())
	<-making
	if err := a.HandleVM(context.Background(), commands.Command{Type: "vm.delete", Data: []byte(deleteFirst)}); err != nil {
		t.Fatal(err)
	}
	close(release)
	a.machine.work.Wait()
	if changes(first) != "create delete" || first.exists || !a.isVMGone("symphony-host") {
		t.Fatalf("first %q", changes(first))
	}
}

func TestADeletionThatIsNotThisMachinesVMsIsRefused(t *testing.T) {
	for _, c := range []struct{ kind, data, says string }{
		{"vm.delete", `{"host_id":"hst_vm"}`, "names no host VM"},
		{"vm.delete", `{"host_id":"hst_other","name":"symphony-host"}`, ""},
		{"named_vm.delete", `{"host_id":"hst_other","name":"android"}`, ""},
		{"named_vm.delete", `{"host_id":"hst_odd","name":"odd"}`, "odd can't be opened"},
	} {
		a, first, android := machineWithTwoVMs(t, &symphony{})
		a.Fleet.(*fakeFleet).made = []string{"android", "odd"}
		if err := send(t, a, c.kind, c.data); !declined(err) || !strings.Contains(err.Error(), c.says) || changes(first)+changes(android) != "" {
			t.Fatalf("%s: %v, first %q, android %q", c.data, err, changes(first), changes(android))
		}
		if kept, _ := a.deletedVMs().All(); len(kept) != 0 {
			t.Fatalf("%s: kept %+v", c.data, kept)
		}
	}
	// One the machine has nothing of is gone already.
	for _, fleet := range []Fleet{nil, &fakeFleet{}} {
		a, _, _ := machineWithTwoVMs(t, &symphony{})
		a.Fleet = fleet
		if err := send(t, a, "named_vm.delete", `{"host_id":"hst_ios","name":"ios"}`); err != nil || !a.isVMGone("ios") {
			t.Fatalf("%v", err)
		}
	}
	// One the machine holds and did not open at its start is opened for it.
	a, _, _ := machineWithTwoVMs(t, &symphony{})
	ios := &fakeVM{exists: true, owner: hostvm.Owner{MachineID: "hst_1", HostID: "hst_ios"}}
	a.Fleet = &fakeFleet{vms: map[string]*fakeVM{"ios": ios}, made: []string{"ios"}}
	if err := send(t, a, "named_vm.delete", `{"host_id":"hst_ios","name":"ios"}`); err != nil || changes(ios) != "delete" || a.knownVM("ios") != nil {
		t.Fatalf("%v, ios %q", err, changes(ios))
	}
}

// What the machine holds under the name is deleted only when it is the VM Symphony means.
func TestAVMThatIsNotTheOneAskedForIsLeftAlone(t *testing.T) {
	for says, vm := range map[string]*fakeVM{
		"made for another pairing": {exists: true, owner: hostvm.Owner{MachineID: "hst_before", HostID: "hst_vm"}},
		"is host hst_other's":      {exists: true, owner: hostvm.Owner{MachineID: "hst_1", HostID: "hst_other"}},
		errMadeByHand.Error():      {exists: true},
		"it can't be read":         {fail: map[string]error{"inspect": errors.New("it can't be read")}},
	} {
		a := machineAgent(t, &symphony{}, vm)
		if err := a.Start(context.Background()); err != nil {
			t.Fatal(err)
		}
		first := a.firstVM()
		if err := a.deletedVMs().Keep(first.name, deletedAs("hst_vm")); err != nil {
			t.Fatal(err)
		}
		if err := first.delete(context.Background()); err == nil || !strings.Contains(err.Error(), says) || changes(vm) != "" {
			t.Fatalf("%q: %v, %q", says, err, changes(vm))
		}
	}
}

// A machine that can't read, or keep, what was deleted from it makes no VM and takes no deletion.
func TestAMachineThatCannotReadWhatWasDeletedMakesNoVM(t *testing.T) {
	fake := &symphony{}
	fake.answers(`[]`, `,"first_vm_deleted":true`)
	vm := &fakeVM{}
	a := machineAgent(t, fake, vm)
	if err := os.WriteFile(filepath.Join(a.StateDir, "deleted-vms.json"), []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	passes(t, fake, a, 3)
	if changes(vm) != "" || !strings.Contains(fake.lastReport().Error, "which host VMs were deleted from this machine could not be read") {
		t.Fatalf("%q, error %q", changes(vm), fake.lastReport().Error)
	}
	if err := a.takeDeletion(context.Background(), vmCommand{HostID: "hst_ios", Name: "ios"}); !declined(err) {
		t.Fatalf("%v", err)
	}
	if err := a.firstVM().delete(context.Background()); err == nil {
		t.Fatal("deleted")
	}
	if err := a.readmitName("ios", "hst_ios"); err == nil {
		t.Fatal("readmitted")
	}
}

// Symphony tells an agent that lost what it kept that the first VM was deleted; one that is there all the same stays.
func TestAnAgentThatLostWhatItKeptHearsThatTheFirstVMWasDeleted(t *testing.T) {
	fake := &symphony{}
	fake.answers(`[]`, `,"first_vm_deleted":true`)
	none := &fakeVM{}
	a := machineAgent(t, fake, none)
	a.firstVM().settings = nil
	passes(t, fake, a, 3)
	if !a.isVMGone("symphony-host") || !a.Board.Snapshot().FirstVMDeleted || changes(none) != "" {
		t.Fatalf("first %q", none.seen())
	}
	there := &fakeVM{exists: true, owner: madeForThisMachine, state: "Running"}
	a = machineAgent(t, &symphony{answer: fake.answer}, there)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	a.MachinePass(context.Background())
	a.machine.work.Wait()
	if a.isVMGone("symphony-host") || changes(there) != "" {
		t.Fatalf("first %q", there.seen())
	}
}

func deletedAs(hostID string) state.DeletedVM { return state.DeletedVM{HostID: hostID} }
