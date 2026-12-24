package hyperv

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/hostvm"
)

// Two VMs of one machine: each has its own address, disk and seed, the network and the image are made once, and
// making, or recreating, one names nothing of the other's.
func TestSecondHyperVVMHasItsOwnAddressSeedAndDisk(t *testing.T) {
	run := &seedRunner{fakeRunner: fakeRunner{answers: map[string]string{"Get-VMSwitch": `{"switches":1,"address":true,"nat":true}`}}}
	first, fetched := testVM(t, run)
	fleet := Fleet{First: first}
	opened, err := fleet.Open("android", "192.168.231.11")
	if err != nil {
		t.Fatal(err)
	}
	second := opened.(*VM)
	making := map[*VM]string{}
	networks := map[*VM]string{}
	for _, vm := range []*VM{first, second} {
		run.scripts, run.dir = nil, vm.Dir
		if err := vm.EnsureNetwork(context.Background()); err != nil {
			t.Fatal(err)
		}
		if err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "#cloud-config\n"}, settings, owner); err != nil {
			t.Fatal(err)
		}
		// What qemu-img would have made.
		if err := os.WriteFile(vm.disk(), []byte("a site"), 0o600); err != nil {
			t.Fatal(err)
		}
		making[vm], networks[vm] = run.all(), run.files["network-config"]
	}
	if *fetched != 1 || strings.Contains(making[first]+making[second], "New-VMSwitch") || strings.Contains(making[first]+making[second], "New-NetNat") {
		t.Fatalf("fetched %d, scripts:\n%s\n%s", *fetched, making[first], making[second])
	}
	if !strings.Contains(networks[first], "192.168.231.10/24") || !strings.Contains(networks[second], "192.168.231.11/24") {
		t.Fatalf("networks:\n%s\n%s", networks[first], networks[second])
	}
	if first.seedDisk() == second.seedDisk() || !strings.Contains(making[second], quote(second.seedDisk())) || !strings.Contains(making[second], "New-VM -Name 'android'") {
		t.Fatalf("second:\n%s", making[second])
	}

	run.scripts = nil
	if err := second.Recreate(context.Background(), hostvm.Provisioning{Identity: "#cloud-config\n"}, settings, owner); err != nil {
		t.Fatal(err)
	}
	if err := second.RemoveSeed(context.Background()); err != nil {
		t.Fatal(err)
	}
	for _, of := range []string{quote(first.Name), quote(first.disk()), quote(first.seedDisk()), GuestAddress + "'"} {
		if strings.Contains(making[second]+run.all(), of) {
			t.Fatalf("the second VM's scripts name the first's %s:\n%s", of, run.all())
		}
	}
	if data, _ := os.ReadFile(first.disk()); string(data) != "a site" {
		t.Fatalf("the first VM's disk = %q", data)
	}
	// The next agent finds it, with the address it was made with, before Symphony says anything.
	names, err := fleet.List()
	if err != nil || strings.Join(names, " ") != "android" {
		t.Fatalf("%v, %v", names, err)
	}
	for _, address := range []string{"", "192.168.231.40"} {
		if again, err := fleet.Open("android", address); err != nil || again.(*VM).Address != "192.168.231.11" {
			t.Fatalf("%q: %+v, %v", address, again, err)
		}
	}
}

func TestAnotherVMHasAFreeAddressAndAPlainName(t *testing.T) {
	first, _ := testVM(t, &fakeRunner{})
	fleet := Fleet{First: first, Fetch: Download}
	taken := hostvm.FolderOf(first.Dir, "ios")
	if err := os.MkdirAll(taken, 0o700); err != nil {
		t.Fatal(err)
	}
	for name, text := range map[string]string{"ios.vhdx": "", "address": "192.168.231.12\n"} {
		if err := os.WriteFile(filepath.Join(taken, name), []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	for _, c := range []struct{ name, address string }{
		{"android", ""}, {"android", "nowhere"}, {"android", "10.0.0.5"}, {"android", GatewayAddress}, {"android", GuestAddress},
		{"android", "192.168.231.0"}, {"android", "192.168.231.255"}, {"android", "192.168.231.12"},
		{"symphony-host", "192.168.231.11"}, {"../x", "192.168.231.11"}, {"Android", "192.168.231.11"}, {"", "192.168.231.11"},
	} {
		if vm, err := fleet.Open(c.name, c.address); err == nil {
			t.Fatalf("%+v opened %+v", c, vm)
		}
	}
	if _, err := fleet.Open("android", "192.168.231.11"); err != nil {
		t.Fatal(err)
	}
}

// A stop shuts the guest down, keeps Windows from starting it and is noted; a start undoes all three.
func TestStopKeepsTheVMOffUntilStart(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{"ConvertTo-Json": `{"exists":true,"state":"Off"}`}}
	vm, _ := testVM(t, run)
	if err := vm.Stop(context.Background()); err != nil {
		t.Fatal(err)
	}
	script := run.scripts[0]
	if !strings.Contains(script, "Set-VM -Name 'symphony-host' -AutomaticStartAction Nothing") || !strings.Contains(script, "Stop-VM -Name 'symphony-host' -Force -AsJob | Wait-Job -Timeout 180") || strings.Contains(script, "Start-VM") {
		t.Fatalf("script:\n%s", script)
	}
	if state, err := vm.Inspect(context.Background()); err != nil || !state.Stopped {
		t.Fatalf("%+v, %v", state, err)
	}
	run.scripts = nil
	if err := vm.Start(context.Background()); err != nil || !strings.Contains(run.all(), "-AutomaticStartAction Start") || !strings.Contains(run.all(), "Start-VM -Name 'symphony-host'") {
		t.Fatalf("%v, scripts:\n%s", err, run.all())
	}
	if state, _ := vm.Inspect(context.Background()); state.Stopped {
		t.Fatalf("%+v", state)
	}

	// One that could not be stopped starts with Windows again, and is not said to be stopped.
	run.scripts, run.fail = nil, "AutomaticStartAction Nothing"
	if err := vm.Stop(context.Background()); err == nil || !strings.Contains(run.all(), "-AutomaticStartAction Start") || vm.stop().Noted() {
		t.Fatalf("%v, scripts:\n%s", err, run.all())
	}
	for _, fail := range []string{"AutomaticStartAction Start", "Start-VM"} {
		run.fail = fail
		if err := vm.stop().Note(); err != nil {
			t.Fatal(err)
		}
		if err := vm.Start(context.Background()); err == nil || !vm.stop().Noted() {
			t.Fatalf("%s: %v", fail, err)
		}
	}
}

// Removing a switch made twice moves every VM that is on one of them to the one kept.
func TestADuplicateSwitchsRemovalReconnectsEveryVMOnIt(t *testing.T) {
	if !strings.Contains(removeDuplicateSwitches, "Get-VM | Get-VMNetworkAdapter") || !strings.Contains(removeDuplicateSwitches, "$switches.Id -contains $_.SwitchId") {
		t.Fatal("a VM on a removed switch is left on none")
	}
}

// A deletion takes the VM, its disks and all the machine keeps of it, its address with it; the image, the set-up's copy
// and the network, which the machine's others share, stay.
func TestDeleteTakesTheVMAndWhatTheMachineKeepsOfItAlone(t *testing.T) {
	for _, name := range []string{"symphony-host", "android"} {
		run := &fakeRunner{}
		first, _ := testVM(t, run)
		opened, err := Fleet{First: first}.Open("android", "192.168.231.11")
		if err != nil {
			t.Fatal(err)
		}
		android := opened.(*VM)
		deleted, other := first, android
		if name == "android" {
			deleted, other = android, first
		}
		shared := filepath.Join(first.Dir, "images", "noble.vhdx")
		files := func(vm *VM) []string {
			return []string{filepath.Join(vm.seedDir(), "user-data"), vm.stop().Path, vm.making().Path}
		}
		for _, file := range append(append(files(first), files(android)...), shared, android.addressPath()) {
			if err := errors.Join(os.MkdirAll(filepath.Dir(file), 0o700), os.WriteFile(file, []byte("192.168.231.11"), 0o600)); err != nil {
				t.Fatal(err)
			}
		}
		if err := deleted.Delete(context.Background()); err != nil {
			t.Fatal(err)
		}
		script := run.all()
		for _, want := range []string{"$_.Name -eq " + quote(name) + " }", "Stop-VM -VM $_ -TurnOff -Force", "Remove-VM -VM $_ -Force", quote(deleted.seedDisk()),
			"if (Test-Path -Path " + quote(deleted.disk()) + ") { throw"} {
			if !strings.Contains(script, want) {
				t.Fatalf("missing %q in\n%s", want, script)
			}
		}
		if len(run.scripts) != 1 || strings.Contains(script, quote(other.disk())) || strings.Contains(script, "Switch") {
			t.Fatalf("scripts:\n%s", script)
		}
		for _, gone := range files(deleted) {
			if _, err := os.Stat(gone); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("%s: %v", gone, err)
			}
		}
		for _, kept := range append(files(other), shared) {
			if _, err := os.Stat(kept); err != nil {
				t.Fatal(err)
			}
		}
		if _, err := os.Stat(android.Dir); (err != nil) != (name == "android") {
			t.Fatalf("android's folder: %v", err)
		}
		if err := deleted.Delete(context.Background()); err != nil {
			t.Fatalf("asked again: %v", err)
		}
		run.fail = "Remove-VM"
		if err := deleted.Delete(context.Background()); err == nil || !strings.Contains(err.Error(), "deleting the host VM: refused") {
			t.Fatalf("%v", err)
		}
	}
}

func TestADeletionThatLeavesAFileSaysSo(t *testing.T) {
	vm, _ := testVM(t, &fakeRunner{})
	if err := os.MkdirAll(filepath.Join(vm.stop().Path, "x"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := vm.Delete(context.Background()); err == nil || !strings.Contains(err.Error(), "deleting the host VM") {
		t.Fatalf("%v", err)
	}
}
