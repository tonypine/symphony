package tart

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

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

// silentAfterCopy is a guest that answers until the set-up's copy is kept, and never after: what nobody logged in at
// the copy's first boot did to tart exec (trial 3, 2026-12-18).
type silentAfterCopy struct {
	*fakeRunner
	vm *VM
}

func (s silentAfterCopy) Run(ctx context.Context, stdin, program string, args ...string) (string, error) {
	copied := strings.Contains(s.seen(), "tart clone symphony-host symphony.set-up.")
	answer, err := s.fakeRunner.Run(ctx, stdin, program, args...)
	line := strings.Join(args, " ")
	switch {
	case copied && strings.HasPrefix(line, "exec symphony-host /usr/bin/true"):
		return "", errors.New("signal: killed")
	case copied && "tart "+line == listLocal:
		return copyOf(s.vm), nil
	}
	return answer, err
}

// A copy whose VMs never answer at their first boot is no copy: it goes with the VM, with what tart said, and the next VM
// is set up again, whether this VM was set up itself or made of the copy.
func TestACopyWhoseVMNeverAnswersIsRemoved(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{get: imageDisk}}
	vm := testVM(t, run)
	vm.Run, vm.GuestWait = silentAfterCopy{run, vm}, 0
	if err := os.MkdirAll(vm.Dir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(vm.runLog(), []byte("guest has stopped the virtual machine\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	err := vm.Create(context.Background(), hostvm.Provisioning{SetUp: "set up", Identity: "identity"}, settings, owner)
	want := "the set-up's copy " + vm.copyName() + " it was made from is removed: the next VM is set up again"
	if err == nil || !strings.Contains(err.Error(), "never answered") || !strings.Contains(err.Error(), "tart run said: guest has stopped the virtual machine") ||
		!strings.Contains(err.Error(), want) || !strings.Contains(run.seen(), "tart delete "+vm.copyName()) {
		t.Fatalf("err = %v\n%s", err, run.seen())
	}
	if strings.Count(run.seen(), guestScript) != 1 {
		t.Fatalf("the identity ran:\n%s", run.seen())
	}

	// Made of the copy: the copy goes too.
	fromCopy := &fakeRunner{answers: map[string]string{get: imageDisk}, fail: map[string]int{"tart exec symphony-host /usr/bin/true": -1}}
	second := testVM(t, fromCopy)
	second.GuestWait = 0
	fromCopy.answers[listLocal] = copyOf(second)
	err = second.Create(context.Background(), hostvm.Provisioning{SetUp: "set up", Identity: "identity"}, settings, owner)
	if err == nil || !strings.Contains(err.Error(), "is removed") || !strings.Contains(fromCopy.seen(), "tart delete "+second.copyName()) {
		t.Fatalf("err = %v\n%s", err, fromCopy.seen())
	}
	if strings.Contains(err.Error(), "tart run said") {
		t.Fatalf("no run log, nothing said: %v", err)
	}

	// One whose copy can't be removed says so; one made of the image with no set-up keeps what it has.
	stuck := &fakeRunner{answers: map[string]string{get: imageDisk}, fail: map[string]int{"tart exec symphony-host /usr/bin/true": -1, "tart delete " + second.copyName(): -1}}
	third := testVM(t, stuck)
	third.GuestWait = 0
	stuck.answers[listLocal] = copyOf(third)
	if err := third.Create(context.Background(), hostvm.Provisioning{Identity: "identity"}, settings, owner); err == nil || !strings.Contains(err.Error(), "could not be removed") {
		t.Fatalf("err = %v", err)
	}
	plain := &fakeRunner{answers: map[string]string{get: imageDisk}, fail: map[string]int{"tart exec symphony-host /usr/bin/true": -1}}
	fourth := testVM(t, plain)
	fourth.GuestWait = 0
	if err := fourth.Create(context.Background(), hostvm.Provisioning{Identity: "identity"}, settings, owner); err == nil || strings.Contains(err.Error(), "copy") {
		t.Fatalf("err = %v\n%s", err, plain.seen())
	}
}

// A copy a VM answered from, made of it or the VM whose set-up kept it, is a good one: a later VM's silence is that
// VM's, or a Mac too busy, and the copy stays for the next.
func TestACopyAVMAnsweredFromIsKeptWhenAnotherNeverAnswers(t *testing.T) {
	for _, madeOfTheCopy := range []bool{true, false} {
		answeredFromTheCopy(t, madeOfTheCopy)
	}
}

func answeredFromTheCopy(t *testing.T, madeOfTheCopy bool) {
	t.Helper()
	answered := &fakeRunner{answers: map[string]string{get: imageDisk}}
	first := testVM(t, answered)
	if madeOfTheCopy {
		answered.answers[listLocal] = copyOf(first)
	}
	if err := first.Create(context.Background(), hostvm.Provisioning{SetUp: "set up", Identity: "identity"}, settings, owner); err != nil {
		t.Fatal(err)
	}
	if setUp := strings.Contains(answered.seen(), "tart clone symphony-host "+first.copyName()); setUp == madeOfTheCopy {
		t.Fatalf("made of the copy %v, set up %v:\n%s", madeOfTheCopy, setUp, answered.seen())
	}
	opened, err := Fleet{First: first}.Open("other", "")
	if err != nil {
		t.Fatal(err)
	}
	silent := &fakeRunner{answers: map[string]string{"tart get other": imageDisk}, fail: map[string]int{"tart exec other /usr/bin/true": -1}}
	silent.answers[listLocal] = copyOf(first)
	other := opened.(*VM)
	other.Run, other.GuestWait = silent, 0
	err = other.Create(context.Background(), hostvm.Provisioning{SetUp: "set up", Identity: "identity"}, settings, hostvm.Owner{MachineID: "hst_1", HostID: "hst_other"})
	if err == nil || !strings.Contains(err.Error(), "never answered") || strings.Contains(silent.seen(), "tart delete "+first.copyName()) ||
		!strings.Contains(err.Error(), "the set-up's copy "+first.copyName()+" it was made from is kept: a VM made of it answered") {
		t.Fatalf("made of the copy %v: err = %v\n%s", madeOfTheCopy, err, silent.seen())
	}
}

// The copy is cloned, kept and deleted by one of the Mac's VMs at a time: one VM's removal of it never comes in the middle
// of another's clone.
func TestTheCopyIsClonedAndDeletedByOneVMAtATime(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{get: imageDisk}, fail: map[string]int{"tart exec symphony-host /usr/bin/true": -1}}
	vm := testVM(t, run)
	vm.GuestWait = 0
	run.answers[listLocal] = copyOf(vm)
	opened, err := Fleet{First: vm}.Open("other", "")
	if err != nil {
		t.Fatal(err)
	}
	sibling := opened.(*VM)
	// The sibling clones while this VM is made: before this VM's clone, and again while its guest is awaited.
	vm.Run = siblingCloning{run, sibling}
	sibling.copying.Lock()
	failed := make(chan error)
	go func() {
		failed <- vm.Create(context.Background(), hostvm.Provisioning{Identity: "identity"}, settings, owner)
	}()
	time.Sleep(20 * time.Millisecond)
	if strings.Contains(run.seen(), "tart clone") {
		t.Fatalf("cloned while a sibling held the copy:\n%s", run.seen())
	}
	_, _ = run.Run(context.Background(), "", "sibling's clone ended")
	sibling.copying.Unlock()
	if err := <-failed; err == nil || !strings.Contains(run.seen(), "tart delete "+vm.copyName()) {
		t.Fatalf("err = %v\n%s", err, run.seen())
	}
	// The sibling's second clone has ended.
	sibling.copying.Lock()
	defer sibling.copying.Unlock()
	seen := run.seen()
	if strings.LastIndex(seen, "sibling's clone ended") > strings.Index(seen, "tart delete "+vm.copyName()) {
		t.Fatalf("the copy was deleted during a sibling's clone:\n%s", seen)
	}
}

// siblingCloning is a runner during whose first wait for the guest a sibling clones the copy for a while.
type siblingCloning struct {
	*fakeRunner
	sibling *VM
}

func (s siblingCloning) Run(ctx context.Context, stdin, program string, args ...string) (string, error) {
	if strings.Join(args, " ") == "exec symphony-host /usr/bin/true" && !strings.Contains(s.seen(), "sibling clones") {
		s.sibling.copying.Lock()
		_, _ = s.fakeRunner.Run(ctx, "", "sibling clones")
		go func() {
			time.Sleep(20 * time.Millisecond)
			_, _ = s.fakeRunner.Run(ctx, "", "sibling's clone ended")
			s.sibling.copying.Unlock()
		}()
	}
	return s.fakeRunner.Run(ctx, stdin, program, args...)
}
