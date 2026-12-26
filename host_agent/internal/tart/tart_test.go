package tart

import (
	"context"
	"errors"
	"log"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/hostvm"
)

// fakeRunner records every command line (program's base name, then its arguments) and what went to
// its standard input; it answers the first answer whose key the line starts with, and fails the
// lines that start with a key of fail.
type fakeRunner struct {
	mu      sync.Mutex
	lines   []string
	stdins  map[string]string
	answers map[string]string
	fail    map[string]int
}

func (f *fakeRunner) Run(_ context.Context, stdin, program string, args ...string) (string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	line := strings.Join(append([]string{filepath.Base(program)}, args...), " ")
	f.lines = append(f.lines, line)
	if stdin != "" {
		if f.stdins == nil {
			f.stdins = map[string]string{}
		}
		f.stdins[line] = stdin
	}
	for key, times := range f.fail {
		if strings.HasPrefix(line, key) && times != 0 {
			f.fail[key] = times - 1
			return "", errors.New(key + " refused")
		}
	}
	for key, answer := range f.answers {
		if strings.HasPrefix(line, key) {
			return answer, nil
		}
	}
	if line == listLocal {
		if strings.Contains(strings.Join(f.lines, "\n"), "tart clone") {
			return oneVM, nil
		}
		return noVM, nil
	}
	return "", nil
}

func (f *fakeRunner) seen() string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return strings.Join(f.lines, "\n")
}

const (
	noVM       = `[{"Name":"ci-macos","State":"running"}]`
	oneVM      = `[{"Name":"ci-macos","State":"running"},{"Name":"symphony-host","State":"running"}]`
	running    = `{"CPU":4,"Memory":8192,"Disk":100,"State":"running"}`
	imageDisk  = `{"CPU":4,"Memory":8192,"Disk":50,"State":"stopped"}`
	held       = `[{"Name":"` + Image + `"}]`
	listLocal  = "tart list --source local --format json"
	listImages = "tart list --source oci --format json"
	get        = "tart get symphony-host --format json"
)

var (
	settings = hostvm.Settings{CPUCores: 6, MemoryGB: 12, DiskGB: 120}
	owner    = hostvm.Owner{MachineID: "hst_machine", HostID: "hst_vm"}
)

func testVM(t *testing.T, run *fakeRunner) *VM {
	t.Helper()
	root := t.TempDir()
	vm := New(filepath.Join(root, "vm"), "/opt/homebrew/bin/tart")
	vm.LaunchAgents = filepath.Join(root, "LaunchAgents")
	vm.UID = 501
	vm.Run = run
	vm.GuestWait = time.Hour
	vm.Sleep = func(time.Duration) {}
	vm.FreeDiskGB = func() float64 { return 500 }
	vm.ImagesDir = filepath.Join(root, "images")
	if err := os.MkdirAll(vm.ImagesDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(vm.ImagesDir, "Xcode_"+hostvm.XcodeVersion+"_Apple_silicon.xip"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	return vm
}

func TestTheVMIsAMacOSVMWhoseNetworkNeedsNothing(t *testing.T) {
	run := &fakeRunner{}
	vm := testVM(t, run)
	if vm.GuestPlatform() != hostvm.PlatformMacOS || vm.Name != "symphony-host" || vm.Image != Image {
		t.Fatalf("vm = %+v", vm)
	}
	if err := vm.EnsureNetwork(context.Background()); err != nil || run.seen() != "" {
		t.Fatalf("err = %v, commands %q", err, run.seen())
	}
	if err := vm.RemoveSeed(context.Background()); err != nil || run.seen() != "" {
		t.Fatalf("err = %v, commands %q", err, run.seen())
	}
}

func TestLockDownLeavesTheFolderToThePersonOnly(t *testing.T) {
	vm := testVM(t, &fakeRunner{})
	if err := os.MkdirAll(vm.Dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := vm.LockDown(context.Background()); err != nil {
		t.Fatal(err)
	}
	if info, err := os.Stat(vm.Dir); err != nil || info.Mode().Perm() != 0o700 {
		t.Fatalf("mode %v, %v", info.Mode(), err)
	}
	vm.Dir = filepath.Join(vm.Dir, "file", "x")
	os.WriteFile(filepath.Dir(vm.Dir), nil, 0o600)
	if err := vm.LockDown(context.Background()); err == nil {
		t.Fatal("a folder that cannot be made is an error")
	}
}

func TestInspect(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{listLocal: oneVM, get: running, "tart ip": "192.168.64.7\n"}}
	vm := testVM(t, run)
	os.MkdirAll(vm.Dir, 0o700)
	os.WriteFile(filepath.Join(vm.Dir, "symphony-host.owner"), []byte(owner.Notes()+"\n"), 0o600)
	state, err := vm.Inspect(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	want := hostvm.State{Exists: true, State: "Running", GuestReachable: true, Address: "192.168.64.7", CPUCores: 4, MemoryGB: 8, DiskGB: 100, Owner: owner}
	if state != want {
		t.Fatalf("state = %+v", state)
	}
	if !strings.Contains(run.seen(), "ping -c 1 -t 2 192.168.64.7") || !strings.Contains(run.seen(), "tart ip symphony-host --wait 1") {
		t.Fatalf("commands %s", run.seen())
	}

	// The image tart holds is the least disk a VM has, made or not.
	run.answers[listImages] = `[{"Name":"` + Image + `","Disk":120}]`
	if state, _ := vm.Inspect(context.Background()); state.ImageDiskGB != 120 {
		t.Fatalf("state = %+v", state)
	}
	run.answers[listLocal] = noVM
	if state, _ := vm.Inspect(context.Background()); state.Exists || state.ImageDiskGB != 120 {
		t.Fatalf("state = %+v", state)
	}
	run.answers[listLocal] = oneVM
	delete(run.answers, listImages)

	// A guest that does not answer its ping, or has no address yet.
	run.fail = map[string]int{"ping": -1}
	if state, _ := vm.Inspect(context.Background()); state.GuestReachable || state.Address != "192.168.64.7" {
		t.Fatalf("state = %+v", state)
	}
	run.fail = map[string]int{"tart ip": -1}
	if state, _ := vm.Inspect(context.Background()); state.GuestReachable || state.Address != "" {
		t.Fatalf("state = %+v", state)
	}
}

func TestInspectSaysTartsStatesInTheWordsOfAWindowsMachinesVM(t *testing.T) {
	for tartState, want := range map[string]string{"running": "Running", "stopped": "Off", "suspended": "Saved", "starting": "starting"} {
		run := &fakeRunner{answers: map[string]string{listLocal: oneVM, get: `{"CPU":2,"Memory":4096,"Disk":60,"State":"` + tartState + `"}`}}
		state, err := testVM(t, run).Inspect(context.Background())
		if err != nil || state.State != want || state.Owner != (hostvm.Owner{}) {
			t.Fatalf("%s: state %+v, %v", tartState, state, err)
		}
		if want != "Running" && strings.Contains(run.seen(), "tart ip") {
			t.Fatalf("%s: asked an address of a VM that does not run", tartState)
		}
	}
}

func TestInspectOfNoVMAndOfWhatDoesNotRead(t *testing.T) {
	state, err := testVM(t, &fakeRunner{answers: map[string]string{listLocal: noVM}}).Inspect(context.Background())
	if err != nil || state.Exists {
		t.Fatalf("state %+v, %v", state, err)
	}
	for name, run := range map[string]*fakeRunner{
		"list fails":      {fail: map[string]int{listLocal: -1}},
		"list unreadable": {answers: map[string]string{listLocal: "nope"}},
		"get fails":       {answers: map[string]string{listLocal: oneVM}, fail: map[string]int{get: -1}},
		"get unreadable":  {answers: map[string]string{listLocal: oneVM, get: "nope"}},
	} {
		if _, err := testVM(t, run).Inspect(context.Background()); err == nil || !strings.Contains(err.Error(), "the host VM's state") {
			t.Fatalf("%s: err = %v", name, err)
		}
	}
}

func TestFetchImagePullsOnlyWhatTartDoesNotHold(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{listImages: held}}
	vm := testVM(t, run)
	var stages []string
	vm.Stage = func(stage string, _, _ int64) { stages = append(stages, stage) }
	if err := vm.FetchImage(context.Background()); err != nil || strings.Contains(run.seen(), "pull") || len(stages) != 0 {
		t.Fatalf("err = %v, commands %s", err, run.seen())
	}
	run.answers[listImages] = "[]"
	if err := vm.FetchImage(context.Background()); err != nil || !strings.Contains(run.seen(), "tart pull "+Image) || strings.Join(stages, " ") != hostvm.StageImage {
		t.Fatalf("err = %v, commands %s, stages %v", err, run.seen(), stages)
	}
	run.fail = map[string]int{"tart pull": -1}
	if err := vm.FetchImage(context.Background()); err == nil || !strings.Contains(err.Error(), "the host VM's image") {
		t.Fatalf("err = %v", err)
	}
	for _, failing := range []*fakeRunner{{fail: map[string]int{listImages: -1}}, {answers: map[string]string{listImages: "nope"}}} {
		if err := testVM(t, failing).FetchImage(context.Background()); err == nil {
			t.Fatal("a list that fails or does not read is an error")
		}
	}
}

// Create clones the image, gives the VM its settings (the disk grown from the image's), keeps the
// owner, loads the job that runs it, waits for the guest's agent and runs the provisioning script
// as root, on standard input.
func TestCreate(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{get: imageDisk}, fail: map[string]int{"tart exec symphony-host /usr/bin/true": 2, "launchctl print": -1}}
	vm := testVM(t, run)
	vm.LockDown(context.Background())
	var stages []string
	vm.Stage = func(stage string, _, _ int64) { stages = append(stages, stage) }
	if err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "#!/bin/sh\necho token\n"}, settings, owner); err != nil {
		t.Fatal(err)
	}
	want := []string{
		listLocal,
		"launchctl bootout gui/501/" + Label,
		"tart stop symphony-host",
		listLocal,
		"tart clone " + Image + " symphony-host",
		get,
		"tart set symphony-host --cpu 6 --memory 12288 --display 2560x1440 --disk-size 120",
		"launchctl print gui/501/" + Label,
		"launchctl bootstrap gui/501 " + filepath.Join(vm.LaunchAgents, Label+".plist"),
		"tart exec symphony-host /usr/bin/true",
		"tart exec symphony-host /usr/bin/true",
		"tart exec symphony-host /usr/bin/true",
		"tart exec -i symphony-host /usr/bin/sudo -n /bin/sh -s",
		// Restarted, its disk synced first, so the desktop user logs in and the agent starts at boot.
		"tart exec symphony-host /bin/sync",
		"launchctl bootout gui/501/" + Label,
		"tart stop symphony-host",
		"tart set symphony-host --display 2560x1440",
		"launchctl bootstrap gui/501 " + filepath.Join(vm.LaunchAgents, Label+".plist"),
		"tart exec symphony-host /usr/bin/true",
	}
	if run.seen() != strings.Join(want, "\n") {
		t.Fatalf("commands:\n%s", run.seen())
	}
	if run.stdins["tart exec -i symphony-host /usr/bin/sudo -n /bin/sh -s"] != "#!/bin/sh\necho token\n" {
		t.Fatalf("stdin %v", run.stdins)
	}
	if strings.Join(stages, " ") != hostvm.StageCreate {
		t.Fatalf("stages %v", stages)
	}
	if vm.readOwner() != owner {
		t.Fatalf("owner %+v", vm.readOwner())
	}
	job, err := os.ReadFile(filepath.Join(vm.LaunchAgents, Label+".plist"))
	if err != nil || !strings.Contains(string(job), "<string>/opt/homebrew/bin/tart</string>\n\t\t<string>run</string>\n\t\t<string>--no-graphics</string>\n\t\t<string>--no-audio</string>\n\t\t<string>symphony-host</string>") ||
		!strings.Contains(string(job), "<key>KeepAlive</key>\n\t<true/>") {
		t.Fatalf("job %s, %v", job, err)
	}
}

// A VM whose settings' disk is no larger than the image's keeps the image's: tart only grows it.
func TestCreateKeepsALargerImageDisk(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{get: running}}
	small := hostvm.Settings{CPUCores: 2, MemoryGB: 4, DiskGB: 60}
	vm := testVM(t, run)
	vm.LockDown(context.Background())
	if err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "x"}, small, owner); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(run.seen(), "tart set symphony-host --cpu 2 --memory 4096 --display 2560x1440\n") {
		t.Fatalf("commands %s", run.seen())
	}
}

func TestCreateReportsWhatFails(t *testing.T) {
	for step, want := range map[string]string{
		"tart clone":                        "creating the host VM",
		get:                                 "creating the host VM",
		"tart set":                          "creating the host VM",
		"launchctl bootou":                  "",
		"tart exec -i":                      "provisioning the host VM",
		"tart exec symphony-host /bin/sync": "provisioning the host VM",
		"tart exec symph":                   "the host VM's guest never answered",
		"launchctl bootst":                  "the host VM's auto start",
	} {
		run := &fakeRunner{answers: map[string]string{get: imageDisk}, fail: map[string]int{step: -1, "launchctl print": -1}}
		vm := testVM(t, run)
		vm.LockDown(context.Background())
		vm.GuestWait = 0
		err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "x"}, settings, owner)
		if step == "launchctl bootou" {
			// bootout's failure is no failure: there was no job to stop.
			if err != nil {
				t.Fatalf("%s: %v", step, err)
			}
			continue
		}
		if err == nil || !strings.Contains(err.Error(), want) {
			t.Fatalf("%s: err = %v", step, err)
		}
	}
	// A get whose answer does not read, and an owner file that cannot be written.
	run := &fakeRunner{answers: map[string]string{get: "nope"}}
	if err := testVM(t, run).Create(context.Background(), hostvm.Provisioning{Identity: "x"}, settings, owner); err == nil || !strings.Contains(err.Error(), "the host VM's disk") {
		t.Fatalf("err = %v", err)
	}
	vm := testVM(t, &fakeRunner{answers: map[string]string{get: imageDisk}})
	os.MkdirAll(filepath.Join(vm.ownerPath(), "x"), 0o700)
	if err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "x"}, settings, owner); err == nil || !strings.Contains(err.Error(), "creating the host VM") {
		t.Fatalf("no folder for the owner: err = %v", err)
	}
	vm = testVM(t, &fakeRunner{answers: map[string]string{get: imageDisk}, fail: map[string]int{"launchctl print": -1}})
	vm.LockDown(context.Background())
	os.WriteFile(vm.LaunchAgents, nil, 0o600)
	if err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "x"}, settings, owner); err == nil || !strings.Contains(err.Error(), "the host VM's auto start") {
		t.Fatalf("no folder for the job: err = %v", err)
	}
}

// A provisioning that fails leaves no VM and no owner file, so the next prepare makes the VM again
// (a VM with this machine's owner is only started again); the error keeps the script's last words.
func TestAFailedProvisioningRemovesTheVMSoTheNextPrepareMakesItAgain(t *testing.T) {
	for _, step := range []string{"tart exec -i", "tart exec symphony-host /bin/sync", "tart exec symph", "tart set"} {
		run := &fakeRunner{answers: map[string]string{get: imageDisk}, fail: map[string]int{step: -1, "launchctl print": -1}}
		vm := testVM(t, run)
		vm.LockDown(context.Background())
		vm.GuestWait = 0
		err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "x"}, settings, owner)
		if err == nil || !strings.Contains(err.Error(), step+" refused") || !strings.Contains(err.Error(), "(the VM was removed, to be made again)") {
			t.Fatalf("%s: err = %v", step, err)
		}
		if !strings.HasSuffix(run.seen(), "launchctl bootout gui/501/"+Label+"\ntart stop symphony-host\ntart delete symphony-host") {
			t.Fatalf("%s: commands:\n%s", step, run.seen())
		}
		if vm.making().Unfinished() {
			t.Fatalf("%s: nothing is left, and it reads as half made", step)
		}
		if _, err := os.Stat(vm.ownerPath()); !os.IsNotExist(err) {
			t.Fatalf("%s: the owner file is left: %v", step, err)
		}
		if _, err := os.Stat(vm.jobPath()); !os.IsNotExist(err) {
			t.Fatalf("%s: the VM's launchd job is left: %v", step, err)
		}
	}
}

// The owner file is written only once the script's writes are synced: a creation cut short while
// the script runs (the agent ended, the Mac lost power) leaves a VM with no owner, which the next
// prepare replaces.
func TestTheOwnerIsKeptOnlyOnceTheProvisioningIsSynced(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{get: imageDisk}, fail: map[string]int{"launchctl print": -1}}
	vm := testVM(t, run)
	vm.LockDown(context.Background())
	ownerAt := map[string]bool{}
	vm.Run = ownerWatch{run, vm, ownerAt}
	if err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "x"}, settings, owner); err != nil {
		t.Fatal(err)
	}
	if ownerAt["tart exec -i"] || ownerAt["tart exec symphony-host /bin/sync"] || !ownerAt["tart stop"] || vm.readOwner() != owner {
		t.Fatalf("owner file there at %v", ownerAt)
	}
}

// ownerWatch notes, for each command, whether the VM's owner file was there when it ran.
type ownerWatch struct {
	*fakeRunner
	vm      *VM
	ownerAt map[string]bool
}

func (w ownerWatch) Run(ctx context.Context, stdin, program string, args ...string) (string, error) {
	line := strings.Join(append([]string{filepath.Base(program)}, args...), " ")
	for _, watched := range []string{"tart exec -i", "tart exec symphony-host /bin/sync", "tart stop"} {
		if strings.HasPrefix(line, watched) {
			_, err := os.Stat(w.vm.ownerPath())
			w.ownerAt[watched] = err == nil
		}
	}
	return w.fakeRunner.Run(ctx, stdin, program, args...)
}

// A VM that cannot be removed after a failed provisioning says so beside why it failed.
func TestAFailedProvisioningWhoseVMStaysSaysSo(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{get: imageDisk}, fail: map[string]int{"tart exec -i": -1, "tart delete": -1, "launchctl print": -1}}
	vm := testVM(t, run)
	vm.LockDown(context.Background())
	err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "x"}, settings, owner)
	if err == nil || !strings.Contains(err.Error(), "provisioning the host VM: tart exec -i refused (and removing the VM it left failed: tart delete refused)") {
		t.Fatalf("err = %v", err)
	}
}

// Once the script's writes are synced, the VM has its agent: a restart that fails keeps it, owner
// and all, and its agent starts at its next boot.
func TestARestartThatFailsAfterTheProvisioningKeepsTheVM(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{get: imageDisk}, fail: map[string]int{"launchctl print": -1}}
	vm := testVM(t, run)
	vm.LockDown(context.Background())
	vm.GuestWait = 0
	vm.Run = silentAfterSync{run}
	err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "x"}, settings, owner)
	if err == nil || !strings.Contains(err.Error(), "the host VM's guest never answered") || strings.Contains(run.seen(), "tart delete") || vm.readOwner() != owner {
		t.Fatalf("err = %v, owner %+v, commands:\n%s", err, vm.readOwner(), run.seen())
	}
}

// silentAfterSync is a guest that answers until its disk is synced, and never after: its restart
// does not come back.
type silentAfterSync struct{ *fakeRunner }

func (s silentAfterSync) Run(ctx context.Context, stdin, program string, args ...string) (string, error) {
	output, err := s.fakeRunner.Run(ctx, stdin, program, args...)
	if strings.Contains(s.seen(), "/bin/sync") && strings.HasSuffix(s.seen(), "symphony-host /usr/bin/true") {
		return "", errors.New("no guest")
	}
	return output, err
}

// goneAfterShutdown is a guest that answers until it was told to shut down.
type goneAfterShutdown struct{ *fakeRunner }

func (g goneAfterShutdown) Run(ctx context.Context, stdin, program string, args ...string) (string, error) {
	output, err := g.fakeRunner.Run(ctx, stdin, program, args...)
	if strings.HasSuffix(g.seen(), "symphony-host /usr/bin/true") {
		return "", errors.New("no guest")
	}
	return output, err
}

// A provisioning that worked leaves its output in the machine's log: what it installed and skipped.
func TestAProvisioningThatWorkedIsLogged(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{get: imageDisk, "tart exec -i": "installed: node 22\nskipped: pf anchor (in place)\n"}, fail: map[string]int{"launchctl print": -1}}
	vm := testVM(t, run)
	vm.LockDown(context.Background())
	var logged strings.Builder
	vm.Log = log.New(&logged, "", 0)
	if err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "x"}, settings, owner); err != nil {
		t.Fatal(err)
	}
	if logged.String() != "provisioned the host VM:\ninstalled: node 22\nskipped: pf anchor (in place)\n" {
		t.Fatalf("logged %q", logged.String())
	}
}

func TestEnsureAutoStartLoadsTheJobOnlyWhenItIsNot(t *testing.T) {
	run := &fakeRunner{}
	vm := testVM(t, run)
	if err := vm.EnsureAutoStart(context.Background()); err != nil || strings.Contains(run.seen(), "bootstrap") {
		t.Fatalf("err = %v, commands %s", err, run.seen())
	}
	run.fail = map[string]int{"launchctl print": -1}
	if err := vm.EnsureAutoStart(context.Background()); err != nil || !strings.Contains(run.seen(), "launchctl bootstrap gui/501 ") {
		t.Fatalf("err = %v, commands %s", err, run.seen())
	}
}

// Restart gives a stopped VM its screen, which one made before has not; a tart that refuses it stops
// no restart.
func TestRestartStopsTheJobSetsTheScreenAndStartsTheJobAgain(t *testing.T) {
	run := &fakeRunner{fail: map[string]int{"tart exec": -1, "tart stop": -1, "tart set": -1}}
	vm := testVM(t, run)
	if err := vm.Restart(context.Background()); err != nil {
		t.Fatal(err)
	}
	restarted := "launchctl bootout gui/501/" + Label + "\ntart stop symphony-host\ntart set symphony-host --display 2560x1440\nlaunchctl bootstrap gui/501 " + filepath.Join(vm.LaunchAgents, Label+".plist")
	if run.seen() != "tart exec symphony-host /bin/sync\n"+restarted {
		t.Fatalf("commands:\n%s", run.seen())
	}

	// A guest that answers shuts down by itself first.
	answering := &fakeRunner{}
	vm.Run = goneAfterShutdown{answering}
	if err := vm.Restart(context.Background()); err != nil {
		t.Fatal(err)
	}
	if answering.seen() != "tart exec symphony-host /bin/sync\ntart exec symphony-host /usr/bin/sudo -n /sbin/shutdown -h now\ntart exec symphony-host /usr/bin/true\n"+restarted {
		t.Fatalf("commands:\n%s", answering.seen())
	}
	vm.Run = run
	run.fail = map[string]int{"launchctl bootstrap": -1}
	if err := vm.Restart(context.Background()); err == nil || !strings.Contains(err.Error(), "restarting the host VM") {
		t.Fatalf("err = %v", err)
	}
	os.WriteFile(filepath.Join(filepath.Dir(vm.LaunchAgents), "f"), nil, 0o600)
	vm.LaunchAgents = filepath.Join(filepath.Dir(vm.LaunchAgents), "f", "x")
	if err := vm.Restart(context.Background()); err == nil {
		t.Fatal("a job that cannot be written is an error")
	}
}

// hungGuest is a guest that takes a command and never ends it.
type hungGuest struct{ *fakeRunner }

func (h hungGuest) Run(ctx context.Context, stdin, program string, args ...string) (string, error) {
	output, err := h.fakeRunner.Run(ctx, stdin, program, args...)
	if args[0] == "exec" {
		<-ctx.Done()
		return "", ctx.Err()
	}
	return output, err
}

// A VM whose guest hangs is stopped and started again: no command waits for it without end.
func TestAHungGuestIsRestarted(t *testing.T) {
	run := &fakeRunner{}
	vm := testVM(t, run)
	vm.Run, vm.AnswerWithin = hungGuest{run}, 10*time.Millisecond
	restarted := make(chan error, 1)
	go func() { restarted <- vm.Restart(context.Background()) }()
	select {
	case err := <-restarted:
		if err != nil || !strings.Contains(run.seen(), "tart exec symphony-host /bin/sync\nlaunchctl bootout") || !strings.Contains(run.seen(), "launchctl bootstrap") {
			t.Fatalf("err = %v, commands:\n%s", err, run.seen())
		}
	case <-time.After(10 * time.Second):
		t.Fatalf("the restart waits for the hung guest; commands:\n%s", run.seen())
	}
	vm.GuestWait = 0
	if err := vm.awaitGuest(context.Background()); err == nil {
		t.Fatal("a hung guest never answered")
	}
}

// A program past its limit is over, though what it started keeps its output open.
func TestALimitedProgramEndsWithItsOutputHeldOpen(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()
	started := time.Now()
	if _, err := (Exec{}).Run(ctx, "", "/bin/sh", "-c", "sleep 8 & wait"); err == nil || time.Since(started) > 5*time.Second {
		t.Fatalf("err = %v after %s", err, time.Since(started))
	}
}

func TestRecreateRemovesTheVMAndItsOwnerThenCreatesIt(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{listLocal: oneVM, get: imageDisk}}
	vm := testVM(t, run)
	vm.LockDown(context.Background())
	os.WriteFile(vm.ownerPath(), []byte("symphony-machine=hst_old"), 0o600)
	if err := vm.Recreate(context.Background(), hostvm.Provisioning{Identity: "x"}, settings, owner); err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(run.seen(), "launchctl bootout gui/501/"+Label+"\ntart stop symphony-host\n"+listLocal+"\ntart delete symphony-host\n") ||
		!strings.Contains(run.seen(), "tart clone") || vm.readOwner() != owner {
		t.Fatalf("commands:\n%s\nowner %+v", run.seen(), vm.readOwner())
	}

	// No VM to delete: it is created.
	run = &fakeRunner{answers: map[string]string{listLocal: noVM, get: imageDisk}}
	vm = testVM(t, run)
	vm.LockDown(context.Background())
	if err := vm.Recreate(context.Background(), hostvm.Provisioning{Identity: "x"}, settings, owner); err != nil || strings.Contains(run.seen(), "delete") {
		t.Fatalf("err = %v, commands %s", err, run.seen())
	}

	for name, failing := range map[string]*fakeRunner{
		"list":   {fail: map[string]int{listLocal: -1}},
		"delete": {answers: map[string]string{listLocal: oneVM}, fail: map[string]int{"tart delete": -1}},
	} {
		if err := testVM(t, failing).Recreate(context.Background(), hostvm.Provisioning{Identity: "x"}, settings, owner); err == nil {
			t.Fatalf("%s: a failure is an error", name)
		}
	}
	vm = testVM(t, &fakeRunner{answers: map[string]string{listLocal: noVM}})
	os.MkdirAll(filepath.Join(vm.ownerPath(), "x"), 0o700)
	if err := vm.Recreate(context.Background(), hostvm.Provisioning{Identity: "x"}, settings, owner); err == nil || !strings.Contains(err.Error(), "removing the host VM") {
		t.Fatalf("err = %v", err)
	}
}

func TestReconfigureSetsTheVMAndGivesTheGuestAGrownDisk(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{get: running}}
	vm := testVM(t, run)
	if err := vm.Reconfigure(context.Background(), settings); err != nil {
		t.Fatal(err)
	}
	want := []string{
		get,
		"launchctl bootout gui/501/" + Label,
		"tart stop symphony-host",
		get,
		"tart set symphony-host --cpu 6 --memory 12288 --display 2560x1440 --disk-size 120",
		"launchctl bootstrap gui/501 " + filepath.Join(vm.LaunchAgents, Label+".plist"),
		"tart exec symphony-host /usr/bin/true",
		"tart exec -i symphony-host /usr/bin/sudo -n /bin/sh -s",
	}
	if run.seen() != strings.Join(want, "\n") || !strings.Contains(run.stdins[want[7]], "diskutil apfs resizeContainer disk0s2 0") {
		t.Fatalf("commands:\n%s", run.seen())
	}

	// The same disk: no disk change, nothing asked of the guest.
	run = &fakeRunner{answers: map[string]string{get: running}}
	if err := testVM(t, run).Reconfigure(context.Background(), hostvm.Settings{CPUCores: 2, MemoryGB: 4, DiskGB: 100}); err != nil || strings.Contains(run.seen(), "exec") || strings.Contains(run.seen(), "--disk-size") {
		t.Fatalf("err = %v, commands %s", err, run.seen())
	}
}

func TestReconfigureRefusesAShrinkAndStartsTheVMWhateverFails(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{get: running}}
	err := testVM(t, run).Reconfigure(context.Background(), hostvm.Settings{CPUCores: 2, MemoryGB: 4, DiskGB: 80})
	if !errors.Is(err, hostvm.ErrDiskShrink) || !strings.Contains(err.Error(), "100 GB now") || strings.Contains(run.seen(), "bootout") {
		t.Fatalf("err = %v, commands %s", err, run.seen())
	}
	run = &fakeRunner{answers: map[string]string{get: running}, fail: map[string]int{"tart set": -1}}
	if err := testVM(t, run).Reconfigure(context.Background(), settings); err == nil || !strings.Contains(err.Error(), "reconfiguring the host VM") || !strings.Contains(run.seen(), "bootstrap") {
		t.Fatalf("err = %v, commands %s", err, run.seen())
	}
	run = &fakeRunner{answers: map[string]string{get: running}, fail: map[string]int{"launchctl bootstrap": -1}}
	if err := testVM(t, run).Reconfigure(context.Background(), settings); err == nil || !strings.Contains(err.Error(), "reconfiguring the host VM") {
		t.Fatalf("err = %v", err)
	}
	run = &fakeRunner{fail: map[string]int{get: -1}}
	if err := testVM(t, run).Reconfigure(context.Background(), settings); err == nil || !strings.Contains(err.Error(), "the host VM's disk") {
		t.Fatalf("err = %v", err)
	}
}

func TestJobEscapesItsStrings(t *testing.T) {
	job := Job("/a&b/tart", "<vm>", "l", "/l")
	if !strings.Contains(job, "<string>/a&amp;b/tart</string>") || !strings.Contains(job, "<string>&lt;vm&gt;</string>") {
		t.Fatalf("job %s", job)
	}
}

func TestExecRunsTheProgramWithItsStandardInput(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("the fake program is a shell script")
	}
	program := filepath.Join(t.TempDir(), "tart")
	os.WriteFile(program, []byte("#!/bin/sh\necho \"$@\"\ncat\n[ \"$FAIL\" = 1 ] && exit 3\nexit 0\n"), 0o755)
	output, err := Exec{}.Run(context.Background(), "script\n", program, "exec", "-i", "vm")
	if err != nil || output != "exec -i vm\nscript\n" {
		t.Fatalf("output %q, %v", output, err)
	}
	if output, err := (Exec{}).Run(context.Background(), "", program, "list"); err != nil || output != "list\n" {
		t.Fatalf("output %q, %v", output, err)
	}
	t.Setenv("FAIL", "1")
	_, err = Exec{}.Run(context.Background(), "secret token\n", program, "exec", "-i", "vm", "sh")
	// The error names the subcommand and the VM, never the rest of the command line.
	if err == nil || !strings.HasPrefix(err.Error(), "tart exec -i: exit status 3") {
		t.Fatalf("err = %v", err)
	}
	if tail(strings.Repeat("a", 3000), 10) != strings.Repeat("a", 10) {
		t.Fatal("tail")
	}
}

// A provisioning script that fails says why last: the whole of it reaches the error, after any
// amount of output before it.
func TestAFailedProvisioningScriptsLastWordsReachTheError(t *testing.T) {
	program := filepath.Join(t.TempDir(), "tart")
	failure := "error: provisioning the desktop: WebDriverAgentMac 5.3.0: /usr/bin/xcodebuild build-for-testing exited with status 65; stderr: " +
		strings.Repeat("e", 1500) + "; stdout: " + strings.Repeat("o", 1500)
	os.WriteFile(program, []byte("#!/bin/sh\nyes building | head -2000\necho '"+failure+"' >&2\nexit 1\n"), 0o755)
	_, err := Exec{}.Run(context.Background(), "", program, "exec", "-i", "vm")
	if err == nil || !strings.HasSuffix(err.Error(), "\n"+failure) || !strings.HasPrefix(err.Error(), "tart exec -i: exit status 1: ") {
		t.Fatalf("err = %v", err)
	}
}

// tart's clone writes over a VM of that name: one there is kept, unless its making never ended.
func TestCreateKeepsAVMThatIsThere(t *testing.T) {
	run := &fakeRunner{answers: map[string]string{listLocal: oneVM, get: imageDisk}}
	vm := testVM(t, run)
	var kept *hostvm.ErrKept
	if err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "x"}, settings, owner); !errors.As(err, &kept) || strings.Contains(run.seen(), "clone") || vm.making().Unfinished() {
		t.Fatalf("err = %v, commands %s", err, run.seen())
	}
	if err := vm.making().Begin(); err != nil {
		t.Fatal(err)
	}
	if state, err := vm.Inspect(context.Background()); err != nil || !state.Unfinished {
		t.Fatalf("state %+v, %v", state, err)
	}
	if err := vm.Create(context.Background(), hostvm.Provisioning{Identity: "x"}, settings, owner); err != nil || vm.making().Unfinished() {
		t.Fatalf("err = %v", err)
	}
}

func TestAVMIsGivenToANewPairing(t *testing.T) {
	vm := testVM(t, &fakeRunner{})
	vm.LockDown(context.Background())
	_ = vm.making().Begin()
	if err := errors.Join(vm.SetOwner(context.Background(), owner), vm.Finished()); err != nil || vm.readOwner() != owner || vm.making().Unfinished() {
		t.Fatalf("owner %+v, %v", vm.readOwner(), err)
	}
	vm.Dir = filepath.Join(vm.Dir, "none")
	if err := vm.SetOwner(context.Background(), owner); err == nil {
		t.Fatal("an owner that can't be kept is an error")
	}
}

func TestHardwareIsTheMacsUUID(t *testing.T) {
	ask := func(answer string, fail map[string]int) (string, error) {
		return testVM(t, &fakeRunner{answers: map[string]string{"ioreg": answer}, fail: fail}).Hardware(context.Background())
	}
	id, err := ask(`    "IOPlatformUUID" = "AAAA-1"`, nil)
	if err != nil || id == "" || strings.Contains(id, "AAAA") {
		t.Fatalf("%q, %v", id, err)
	}
	if _, err := ask("+-o J614s", nil); err == nil {
		t.Fatal("no UUID is an error")
	}
	if _, err := ask("", map[string]int{"ioreg": -1}); err == nil {
		t.Fatal("no ioreg is an error")
	}
}
