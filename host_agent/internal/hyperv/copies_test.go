package hyperv

import (
	"context"
	"errors"
	"os"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/hostvm"
)

func TestTheFirstVMIsSetUpAndCopiedBeforeItIsAHosts(t *testing.T) {
	run := &fakeRunner{}
	vm, _ := testVM(t, run)
	if err := vm.Create(context.Background(), hostvm.Provisioning{SetUp: "#cloud-config\nset-up", Identity: "#cloud-config\nidentity"}, settings, owner); err != nil {
		t.Fatal(err)
	}
	if len(run.scripts) != 3 {
		t.Fatalf("scripts:\n%s", run.all())
	}
	setUp, copied, made := run.scripts[0], run.scripts[1], run.scripts[2]
	for _, want := range []string{"convert -O vhdx", "-SizeBytes 20GB", "State -ne 'Off'", "Mount-VHD -Path " + quote(vm.seedDisk()) + " -ReadOnly", "+ ':\\set-up.txt'", "throw $said.Trim()", "Remove-VM -Name 'symphony-host' -Force"} {
		if !strings.Contains(setUp, want) {
			t.Fatalf("missing %q in\n%s", want, setUp)
		}
	}
	// A VM without an owner's notes is not whole.
	if strings.Contains(setUp, "-Notes") {
		t.Fatalf("set up as a host's:\n%s", setUp)
	}
	if !strings.Contains(copied, "-Destination "+quote(vm.copyPath()+".part")+"\nMove-Item -Force -Path "+quote(vm.copyPath()+".part")+" -Destination "+quote(vm.copyPath())) ||
		!strings.Contains(copied, "-Filter 'set-up-*' | Where-Object { $_.FullName -ne "+quote(vm.copyPath())+" } | Remove-Item") {
		t.Fatalf("copy:\n%s", copied)
	}
	if strings.Contains(made, "convert") || strings.Contains(made, "Remove-Item -Force -ErrorAction SilentlyContinue "+quote(vm.disk())) || !strings.Contains(made, "-SizeBytes 100GB") || !strings.Contains(made, "-Notes") {
		t.Fatalf("made of the disk that was set up:\n%s", made)
	}
}

func TestTheNextVMIsMadeOfTheCopy(t *testing.T) {
	run := &fakeRunner{}
	vm, fetched := testVM(t, run)
	if err := os.MkdirAll(vm.ImageDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(vm.copyPath(), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := vm.Create(context.Background(), hostvm.Provisioning{SetUp: "set-up", Identity: "identity"}, settings, owner); err != nil {
		t.Fatal(err)
	}
	if len(run.scripts) != 1 || *fetched != 0 || !strings.Contains(run.scripts[0], "Copy-Item -Force -Path "+quote(vm.copyPath())+" -Destination "+quote(vm.disk())+"\nResize-VHD") {
		t.Fatalf("fetched %d, scripts:\n%s", *fetched, run.all())
	}
	vm.FreeDiskGB = func() float64 { return 10 }
	var low *hostvm.LowDiskError
	if err := vm.FetchImage(context.Background()); !errors.As(err, &low) || low.NeedGB != copyNeedsGB {
		t.Fatalf("err = %v", err)
	}
}

func TestASetUpThatFailsIsNoVMAndACopyThatFailsIsOne(t *testing.T) {
	provisioning := hostvm.Provisioning{SetUp: "set-up", Identity: "identity"}
	vm, _ := testVM(t, &fakeRunner{fail: "State -ne 'Off'"})
	if err := vm.Create(context.Background(), provisioning, settings, owner); err == nil || !strings.Contains(err.Error(), "setting up the host VM") || !vm.making().Unfinished() {
		t.Fatalf("err = %v", err)
	}
	vm, _ = testVM(t, &fakeRunner{fail: "Move-Item"})
	if err := vm.Create(context.Background(), provisioning, settings, owner); err != nil {
		t.Fatal(err)
	}
	vm, fetched := testVM(t, &fakeRunner{})
	vm.FreeDiskGB = func() float64 { return 25 }
	var low *hostvm.LowDiskError
	if err := vm.Create(context.Background(), provisioning, settings, owner); !errors.As(err, &low) || low.NeedGB != setUpNeedsGB || *fetched != 0 {
		t.Fatalf("err = %v, fetched %d", err, *fetched)
	}
}
