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

const guestScript = "tart exec -i symphony-host /usr/bin/sudo -n /bin/sh -s"

// copyOf is tart's list with the VM's copy and an older one beside it, and a VM of the person's.
func copyOf(vm *VM) string {
	return `[{"Name":"` + vm.copyName() + `","State":"stopped"},{"Name":"symphony.set-up.old","State":"stopped"},{"Name":"mine","State":"running"}]`
}

// scriptsRunner keeps every script a guest was given, in order, and the launchd job the VM ran by then.
type scriptsRunner struct {
	*fakeRunner
	job           string
	scripts, jobs []string
}

func (r *scriptsRunner) Run(ctx context.Context, stdin, name string, args ...string) (string, error) {
	if stdin != "" {
		job, _ := os.ReadFile(r.job)
		r.scripts, r.jobs = append(r.scripts, stdin), append(r.jobs, string(job))
	}
	return r.fakeRunner.Run(ctx, stdin, name, args...)
}

// The first VM of an image is set up with nothing of its host, shut down and copied before its identity runs; a
// copy of an older set-up goes, and nothing else does.
func TestTheFirstVMIsSetUpAndCopiedBeforeItIsAHosts(t *testing.T) {
	run := &scriptsRunner{fakeRunner: &fakeRunner{answers: map[string]string{get: imageDisk}}}
	vm := testVM(t, run.fakeRunner)
	vm.Run = run
	run.answers[listLocal] = `[{"Name":"symphony.set-up.old","State":"stopped"},{"Name":"mine","State":"running"}]`
	var stages []string
	vm.Stage = func(stage string, _, _ int64) { stages = append(stages, stage) }
	if err := vm.Create(context.Background(), hostvm.Provisioning{SetUp: "set up", Identity: "identity"}, settings, owner); err != nil {
		t.Fatal(err)
	}
	if strings.Join(run.scripts, ", ") != "set up, identity" {
		t.Fatalf("scripts %q", run.scripts)
	}
	seen := run.seen()
	last := -1
	for _, step := range []string{
		"tart clone " + Image + " symphony-host",
		// The image's disk: a VM of any size starts from the copy.
		"tart set symphony-host --cpu 6 --memory 12288 --display 2560x1440\n",
		guestScript,
		"tart exec symphony-host /bin/sync",
		"tart stop symphony-host",
		"tart clone symphony-host " + vm.copyName(),
		"tart delete symphony.set-up.old",
		"--disk-size 120",
		guestScript,
	} {
		at := strings.Index(seen[last+1:], step)
		if at < 0 {
			t.Fatalf("%q is missing or out of order in\n%s", step, seen)
		}
		last += 1 + at
	}
	if strings.Contains(seen, "delete mine") || strings.Contains(seen, "delete symphony-host") {
		t.Fatalf("only an older copy goes:\n%s", seen)
	}
	if strings.Join(stages, " ") != strings.Join([]string{hostvm.StageCreate, hostvm.StageSetUp, hostvm.StageCreate}, " ") {
		t.Fatalf("stages %v", stages)
	}
	job, _ := os.ReadFile(filepath.Join(vm.LaunchAgents, Label+".plist"))
	if strings.Contains(string(job), "--dir") || !strings.Contains(string(job), "<key>KeepAlive</key>\n\t<true/>") {
		t.Fatalf("the host VM runs without the Mac's images folder: %s", job)
	}
}

// While it is set up the guest reads the images folder, and launchd does not start a VM that shut itself down.
func TestTheSetUpReadsTheImagesFolder(t *testing.T) {
	run := &scriptsRunner{fakeRunner: &fakeRunner{answers: map[string]string{get: imageDisk}, fail: map[string]int{guestScript: -1}}}
	vm := testVM(t, run.fakeRunner)
	vm.Run, run.job = run, filepath.Join(vm.LaunchAgents, Label+".plist")
	err := vm.Create(context.Background(), hostvm.Provisioning{SetUp: "set up", Identity: "identity"}, settings, owner)
	if err == nil || !strings.Contains(err.Error(), "setting up the host VM") {
		t.Fatalf("err = %v", err)
	}
	if len(run.jobs) != 1 || !strings.Contains(run.jobs[0], "<string>--dir=images:"+vm.ImagesDir+":ro</string>\n\t\t<string>symphony-host</string>") ||
		!strings.Contains(run.jobs[0], "<key>KeepAlive</key>\n\t<false/>") {
		t.Fatalf("jobs %q", run.jobs)
	}
	if strings.Contains(run.seen(), "clone symphony-host") {
		t.Fatalf("a set-up that failed is no copy:\n%s", run.seen())
	}
}

func TestTheNextVMIsClonedFromTheCopy(t *testing.T) {
	run := &scriptsRunner{fakeRunner: &fakeRunner{answers: map[string]string{get: imageDisk}}}
	vm := testVM(t, run.fakeRunner)
	vm.Run = run
	run.answers[listLocal] = copyOf(vm)
	if err := vm.Create(context.Background(), hostvm.Provisioning{SetUp: "set up", Identity: "identity"}, settings, owner); err != nil {
		t.Fatal(err)
	}
	if strings.Join(run.scripts, ", ") != "identity" || !strings.Contains(run.seen(), "tart clone "+vm.copyName()+" symphony-host") || strings.Contains(run.seen(), Image) {
		t.Fatalf("scripts %q, commands\n%s", run.scripts, run.seen())
	}
}

func TestACopyThatCantBeKeptCostsThisVMNothing(t *testing.T) {
	for _, failing := range []string{"tart clone symphony-host", "tart delete symphony.set-up.old"} {
		run := &fakeRunner{answers: map[string]string{get: imageDisk, listLocal: `[{"Name":"symphony.set-up.old"}]`}, fail: map[string]int{failing: -1}}
		if err := testVM(t, run).Create(context.Background(), hostvm.Provisioning{SetUp: "set up", Identity: "identity"}, settings, owner); err != nil {
			t.Fatalf("%s: %v", failing, err)
		}
	}
}

func TestWhatANewVMNeedsIsCheckedBeforeAnythingIsErased(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{listImages: held}}
	vm := testVM(t, run)
	vm.FreeDiskGB = func() float64 { return 30 }
	var low *hostvm.LowDiskError
	if err := vm.FetchImage(context.Background()); !errors.As(err, &low) || low.NeedGB != setUpNeedsGB {
		t.Fatalf("err = %v", err)
	}
	if err := os.RemoveAll(vm.ImagesDir); err != nil {
		t.Fatal(err)
	}
	if err := vm.FetchImage(context.Background()); err == nil || !strings.Contains(err.Error(), "Xcode_"+hostvm.XcodeVersion+"_Apple_silicon.xip is not in "+vm.ImagesDir) {
		t.Fatalf("err = %v", err)
	}
	if strings.Contains(run.seen(), "pull") {
		t.Fatalf("nothing is downloaded for it:\n%s", run.seen())
	}
	// A copy needs neither the Xcode nor that much disk.
	run.answers[listLocal] = copyOf(vm)
	if err := vm.FetchImage(context.Background()); err != nil {
		t.Fatal(err)
	}
	vm.FreeDiskGB = func() float64 { return 10 }
	if err := vm.FetchImage(context.Background()); !errors.As(err, &low) || low.NeedGB != copyNeedsGB {
		t.Fatalf("err = %v", err)
	}
}

func TestACopysNameIsNoHostVMs(t *testing.T) {
	name := testVM(t, &fakeRunner{}).copyName()
	if !strings.HasPrefix(name, "symphony.set-up.71d9dc1d6c46.") || hostvm.CheckName(name) == nil {
		t.Fatalf("name %q", name)
	}
}
