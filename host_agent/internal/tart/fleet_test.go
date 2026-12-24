package tart

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/hostvm"
)

func TestSecondMacVMHasItsOwnLaunchdLabel(t *testing.T) {
	run := &fakeRunner{}
	first := testVM(t, run)
	opened, err := Fleet{First: first}.Open("ios", "")
	if err != nil {
		t.Fatal(err)
	}
	second := opened.(*VM)
	for vm, label := range map[*VM]string{first: "com.tonypine.symphony.host-vm", second: "com.tonypine.symphony.host-vm.ios"} {
		if err := vm.EnsureAutoStart(context.Background()); err != nil {
			t.Fatal(err)
		}
		job, err := os.ReadFile(filepath.Join(first.LaunchAgents, label+".plist"))
		if err != nil {
			t.Fatal(err)
		}
		for _, want := range []string{"<string>" + label + "</string>", "<string>" + vm.Name + "</string>", "<key>Nice</key>\n\t<integer>10</integer>", filepath.Join(vm.Dir, "tart-run.log")} {
			if !strings.Contains(string(job), want) {
				t.Fatalf("%s: missing %q in\n%s", label, want, job)
			}
		}
	}

	// What is done to the second names nothing of the first's.
	run.lines = nil
	if err := second.Restart(context.Background()); err != nil {
		t.Fatal(err)
	}
	for _, line := range run.lines {
		if strings.Contains(line, first.Name) || strings.HasSuffix(line, Label) || strings.Contains(line, Label+".plist") {
			t.Fatalf("the first VM is named by %q", line)
		}
	}
}

func TestAVMMadeByHandIsNotOneOfTheMachines(t *testing.T) {
	first := testVM(t, &fakeRunner{})
	fleet := Fleet{First: first}
	if names, err := fleet.List(); err != nil || len(names) != 0 {
		t.Fatalf("%v, %v", names, err)
	}
	for _, file := range []string{"empty/notes", "ios/ios.owner", "Odd/Odd.owner"} {
		path := filepath.Join(first.Dir, "vms", file)
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if names, err := fleet.List(); err != nil || strings.Join(names, " ") != "ios" {
		t.Fatalf("%v, %v", names, err)
	}
	if _, err := fleet.Open("symphony-host", ""); err == nil {
		t.Fatal("the first VM is not one of the others")
	}
}

const stoppedVM = `{"CPU":4,"Memory":8192,"Disk":100,"State":"stopped"}`

// A stop ends the VM's job and disables it, so no login starts it; a start undoes both.
func TestStopKeepsTheVMOffUntilStart(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{get: stoppedVM, listLocal: oneVM}, fail: map[string]int{"launchctl print": -1}}
	vm := testVM(t, run)
	if err := vm.Stop(context.Background()); err != nil {
		t.Fatal(err)
	}
	seen := run.seen()
	disabled, ended := strings.Index(seen, "launchctl disable gui/"), strings.Index(seen, "launchctl bootout gui/")
	if disabled < 0 || ended < disabled || !strings.Contains(seen, "shutdown -h now") || strings.Contains(seen, "bootstrap") {
		t.Fatalf("commands %s", seen)
	}
	if state, err := vm.Inspect(context.Background()); err != nil || !state.Stopped || state.State != "Off" {
		t.Fatalf("%+v, %v", state, err)
	}
	run.lines = nil
	if err := vm.Start(context.Background()); err != nil || vm.stop().Noted() {
		t.Fatal(err)
	}
	if seen := run.seen(); strings.Index(seen, "launchctl enable") > strings.Index(seen, "launchctl bootstrap") || !strings.Contains(seen, "launchctl bootstrap") {
		t.Fatalf("commands %s", seen)
	}
}

func TestAStopOrAStartThatFailsSaysSo(t *testing.T) {
	// It still runs: it is given back to launchd, and is not said to be stopped.
	run := &fakeRunner{answers: map[string]string{get: running}}
	vm := testVM(t, run)
	if err := vm.Stop(context.Background()); err == nil || !strings.Contains(err.Error(), "still runs") || !strings.Contains(run.seen(), "launchctl enable") || vm.stop().Noted() {
		t.Fatalf("%v, commands %s", err, run.seen())
	}
	run = &fakeRunner{fail: map[string]int{"launchctl disable": -1}}
	if err := testVM(t, run).Stop(context.Background()); err == nil || strings.Contains(run.seen(), "bootout") {
		t.Fatalf("%v, commands %s", err, run.seen())
	}
	for _, fail := range []string{"launchctl enable", "launchctl bootstrap"} {
		run = &fakeRunner{fail: map[string]int{fail: -1, "launchctl print": -1}}
		vm = testVM(t, run)
		if err := vm.stop().Note(); err != nil {
			t.Fatal(err)
		}
		if err := vm.Start(context.Background()); err == nil || !vm.stop().Noted() {
			t.Fatalf("%s: %v", fail, err)
		}
	}
}

// A VM that was stopped and is gone is made as one that runs: its job is enabled before it is loaded.
func TestAVMMadeAfterAStopRuns(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{get: running}, fail: map[string]int{"launchctl print": -1}}
	vm := testVM(t, run)
	if err := vm.stop().Note(); err != nil {
		t.Fatal(err)
	}
	if err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "#!/bin/sh\n"}, settings, hostvm.Owner{MachineID: "hst_m", HostID: "hst_v"}); err != nil {
		t.Fatal(err)
	}
	if seen := run.seen(); vm.stop().Noted() || !strings.Contains(seen, "launchctl enable") || strings.Index(seen, "launchctl enable") > strings.Index(seen, "launchctl bootstrap") {
		t.Fatalf("commands %s", seen)
	}
}

// A deletion takes the VM and all the Mac keeps of it, so a VM of its name made later starts from nothing; the machine's
// others, the set-up's copy and the folder they share stay.
func TestDeleteTakesTheVMAndWhatTheMacKeepsOfItAlone(t *testing.T) {
	for _, name := range []string{"symphony-host", "ios"} {
		run := &fakeRunner{answers: map[string]string{listLocal: `[{"Name":"symphony-host"},{"Name":"ios"}]`}}
		first := testVM(t, run)
		opened, err := Fleet{First: first}.Open("ios", "")
		if err != nil {
			t.Fatal(err)
		}
		ios := opened.(*VM)
		deleted, other := first, ios
		if name == "ios" {
			deleted, other = ios, first
		}
		for _, vm := range []*VM{first, ios} {
			if err := errors.Join(vm.LockDown(context.Background()), vm.writeJob(), vm.stop().Note(), vm.making().Begin(),
				os.WriteFile(vm.ownerPath(), nil, 0o600), os.WriteFile(vm.runLog(), nil, 0o600)); err != nil {
				t.Fatal(err)
			}
		}
		run.lines = nil
		if err := deleted.Delete(context.Background()); err != nil {
			t.Fatal(err)
		}
		want := "launchctl bootout gui/501/" + deleted.label() + "\ntart stop " + name + "\n" + listLocal + "\ntart delete " + name + "\nlaunchctl enable gui/501/" + deleted.label()
		if run.seen() != want {
			t.Fatalf("commands:\n%s", run.seen())
		}
		for _, gone := range []string{deleted.ownerPath(), deleted.jobPath(), deleted.runLog(), deleted.stop().Path, deleted.making().Path} {
			if _, err := os.Stat(gone); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("%s: %v", gone, err)
			}
		}
		for _, kept := range []string{other.ownerPath(), other.jobPath(), other.runLog(), other.stop().Path, other.making().Path} {
			if _, err := os.Stat(kept); err != nil {
				t.Fatal(err)
			}
		}
		// Asked again, there is nothing to delete.
		run.answers[listLocal], run.lines = noVM, nil
		if err := deleted.Delete(context.Background()); err != nil || strings.Contains(run.seen(), "delete") {
			t.Fatalf("%v, commands:\n%s", err, run.seen())
		}
	}
}

func TestADeletionThatFailsSaysWhy(t *testing.T) {
	for _, fail := range []string{listLocal, "tart delete", "launchctl enable"} {
		run := &fakeRunner{answers: map[string]string{listLocal: oneVM}, fail: map[string]int{fail: -1}}
		vm := testVM(t, run)
		if err := errors.Join(vm.LockDown(context.Background()), vm.stop().Note()); err != nil {
			t.Fatal(err)
		}
		if err := vm.Delete(context.Background()); err == nil || !strings.Contains(err.Error(), fail+" refused") {
			t.Fatalf("%s: %v", fail, err)
		}
	}
	vm := testVM(t, &fakeRunner{answers: map[string]string{listLocal: noVM}})
	if err := os.MkdirAll(filepath.Join(vm.ownerPath(), "x"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := vm.Delete(context.Background()); err == nil || !strings.Contains(err.Error(), "deleting the host VM") {
		t.Fatalf("%v", err)
	}
}
