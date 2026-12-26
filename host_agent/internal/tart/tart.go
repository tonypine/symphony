// Package tart is a Mac's host VMs, driven through the tart CLI: the counterpart of package hyperv on
// a Windows machine, behind the same methods (agent.VM), so the machine's agent decides the same for
// both. It only translates each step into tart's:
//
//   - the image is a macOS image from an OCI registry (Image), pulled once (FetchImage) and cloned
//     into the VM (Create);
//   - tart's shared NAT network needs nothing made (EnsureNetwork), and the guest's address is the
//     one the NAT gave it (`tart ip`);
//   - a tart VM runs as long as its `tart run` does: a launchd job of the person's session runs it,
//     kept alive and started at login (EnsureAutoStart), so a restart of the agent leaves the VM
//     running;
//   - there is no cloud-init in a macOS guest: Create runs Symphony's provisioning script as root in
//     the guest, through the Tart Guest Agent (`tart exec`), on its standard input, so the
//     enrolment token is never on a command line or on the Mac's disk (RemoveSeed has nothing to
//     remove);
//   - a VM set up and not yet any host's is kept as a copy (copies.go), which the next one is cloned from;
//   - the owner (the enrolment the VM was made for) is kept in a file beside the job, as Hyper-V
//     keeps it in the VM's notes.
//
// Every command goes through a Runner, so tests read the command lines a fake runner was given;
// nothing here starts a VM on the machine that runs the tests.
package tart

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/hostvm"
	"github.com/tonypine/symphony/host_agent/internal/machine"
)

// Image is the macOS image the host VM is cloned from: Cirrus Labs' macOS with Xcode, which carries
// Homebrew, the Tart Guest Agent and an administrator with passwordless sudo. It is pinned: a tag that moves would
// download 69 GB again, and make a VM nobody tried.
const Image = "ghcr.io/cirruslabs/macos-tahoe-xcode@sha256:71d9dc1d6c4614b7ecbb328753124912b43425fc8cf1c4085d7f352026df6601"

// Label is the launchd job that runs the Mac's first VM in the person's session; another VM's ends with its name.
const Label = "com.tonypine.symphony.host-vm"

// screen is the VM's display: an image's own is 1024x768, too small for a desktop suite's windows.
const screen = "2560x1440"

// Runner runs one program with its arguments and, when stdin is not empty, that on its standard
// input; it answers the program's output.
type Runner interface {
	Run(ctx context.Context, stdin, program string, args ...string) (string, error)
}

// Exec runs programs on this Mac.
type Exec struct{}

// failedOutputTailSize is how much of a failed program's output its error keeps, from the end: the
// whole of what the last step of the host VM's provisioning script said when it failed (`symphony-agent
// provision-desktop` prints its step, command, exit status and up to 3000 bytes of that command's
// stderr and stdout last), which reaches Symphony as the step's error.
const failedOutputTailSize = 8000

// Run runs program and answers its output; one that fails answers its output's last lines.
func (Exec) Run(ctx context.Context, stdin, program string, args ...string) (string, error) {
	command := exec.CommandContext(ctx, program, args...)
	if stdin != "" {
		command.Stdin = strings.NewReader(stdin)
	}
	if _, limited := ctx.Deadline(); limited {
		// What it started may keep its output open past its end.
		command.WaitDelay = time.Second
	}
	output, err := command.CombinedOutput()
	if err != nil {
		return string(output), fmt.Errorf("%s %s: %w: %s", filepath.Base(program), strings.Join(firstArguments(args), " "), err, tail(string(output), failedOutputTailSize))
	}
	return string(output), nil
}

// firstArguments are the arguments an error names: the subcommand and the VM, never what follows.
func firstArguments(args []string) []string {
	if len(args) > 2 {
		return args[:2]
	}
	return args
}

func tail(text string, size int) string {
	text = strings.TrimSpace(text)
	if len(text) > size {
		return text[len(text)-size:]
	}
	return text
}

// VM is one host VM of the Mac: the first one (New), or another (Fleet.Open).
type VM struct {
	Name string
	// Dir holds the VM's owner file.
	Dir   string
	Image string
	// Tart, Launchctl and Ping are the programs run.
	Tart      string
	Launchctl string
	Ping      string
	// LaunchAgents is the folder of the person's launchd jobs, and UID the person's user id: the job
	// runs in their session (gui/<uid>), as tart's VMs are the person's.
	LaunchAgents string
	UID          int
	Run          Runner
	// ImagesDir is the person's folder with the Xcode a new VM gets (xcodeFile): Apple gives it only to who signs in.
	ImagesDir string
	// FreeDiskGB is the Mac's free disk, zero when it could not be read.
	FreeDiskGB func() float64
	// GuestWait is how long Create waits for the guest's agent to answer after the VM starts.
	GuestWait time.Duration
	// AnswerWithin is how long the guest has to end a short command: one that hangs answers none.
	AnswerWithin time.Duration
	// Sleep waits between tries (time.Sleep).
	Sleep func(time.Duration)
	// Stage, when set, hears the step of making the VM the driver is at.
	Stage func(stage string, done, total int64)
	// Log, when set, keeps the provisioning script's output of a creation that worked.
	Log *log.Logger
	// pulling is held by one of the Mac's VMs at a time, while it has tart pull the image they share.
	pulling *sync.Mutex
	// copying is held by one of the Mac's VMs at a time, while it clones the set-up's copy, keeps it or deletes it: a
	// copy is never deleted in the middle of a sibling's clone. answeredCopies are the copies a VM made of them answered
	// from, since the agent started: a good copy, which a later VM's silence does not remove.
	copying        *sync.Mutex
	answeredCopies *sync.Map
}

// New is the host VM `symphony-host`, cloned from Image, run by tart at tartPath, its owner kept
// under dir and its launchd job under the person's ~/Library/LaunchAgents.
func New(dir, tartPath string) *VM {
	home, _ := os.UserHomeDir()
	return &VM{
		Name:         hostvm.FirstName,
		Dir:          dir,
		Image:        Image,
		Tart:         tartPath,
		Launchctl:    "/bin/launchctl",
		Ping:         "/sbin/ping",
		LaunchAgents: filepath.Join(home, "Library", "LaunchAgents"),
		UID:          os.Getuid(),
		Run:          Exec{},
		GuestWait:    10 * time.Minute,
		AnswerWithin: 10 * time.Second,
		ImagesDir:    ImagesFolder(home),
		FreeDiskGB:   func() float64 { return machine.New().Read().DiskFreeGB },
		Sleep:        time.Sleep,
		pulling:      &sync.Mutex{},

		copying:        &sync.Mutex{},
		answeredCopies: &sync.Map{},
	}
}

// GuestPlatform is the platform the VM runs: macOS.
func (v *VM) GuestPlatform() string { return hostvm.PlatformMacOS }

// LockDown makes Dir readable by the person only.
func (v *VM) LockDown(context.Context) error {
	if err := os.MkdirAll(v.Dir, 0o700); err != nil {
		return fmt.Errorf("the host VM's folder: %w", err)
	}
	if err := os.Chmod(v.Dir, 0o700); err != nil {
		return fmt.Errorf("locking down the host VM's folder: %w", err)
	}
	return nil
}

// EnsureNetwork has nothing to make: tart's VMs share the Mac's network through its NAT.
func (v *VM) EnsureNetwork(context.Context) error { return nil }

// EnsureAutoStart writes the launchd job that runs the VM (RunCommand, kept alive,
// started at login) and loads it when it is not: the VM then runs.
func (v *VM) EnsureAutoStart(ctx context.Context) error {
	if err := v.writeJob(); err != nil {
		return fmt.Errorf("the host VM's auto start: %w", err)
	}
	if v.jobLoaded(ctx) {
		return nil
	}
	if err := v.startJob(ctx); err != nil {
		return fmt.Errorf("the host VM's auto start: %w", err)
	}
	return nil
}

// FetchImage has what a new VM is made from: the copy of one set up before, or the image, pulled once, and the Xcode
// that goes into it. It refuses on a Mac with too little disk for either.
func (v *VM) FetchImage(ctx context.Context) error {
	v.pulling.Lock()
	defer v.pulling.Unlock()
	copied, err := v.holdsCopy(ctx)
	if err != nil {
		return err
	}
	if copied {
		return hostvm.CheckRoom(v.FreeDiskGB(), copyNeedsGB)
	}
	if _, err := v.xcodeFile(); err != nil {
		return err
	}
	if err := hostvm.CheckRoom(v.FreeDiskGB(), setUpNeedsGB); err != nil {
		return err
	}
	held, _, err := v.heldImage(ctx)
	if err != nil || held {
		return err
	}
	v.stage(hostvm.StageImage, 0, 0)
	if _, err := v.Run.Run(ctx, "", v.Tart, "pull", v.Image); err != nil {
		return fmt.Errorf("the host VM's image: %w", err)
	}
	return nil
}

// heldImage says whether tart holds the image and its disk's size in GB: a VM cloned from it has
// at least that disk, since tart only grows one.
func (v *VM) heldImage(ctx context.Context) (held bool, diskGB int, err error) {
	output, err := v.Run.Run(ctx, "", v.Tart, "list", "--source", "oci", "--format", "json")
	if err != nil {
		return false, 0, fmt.Errorf("the host VM's image: %w", err)
	}
	var images []struct {
		Name string
		Disk int
	}
	if err := json.Unmarshal([]byte(strings.TrimSpace(output)), &images); err != nil {
		return false, 0, fmt.Errorf("the host VM's image: %q: %w", output, err)
	}
	for _, image := range images {
		if image.Name == v.Image {
			return true, image.Disk, nil
		}
	}
	return false, 0, nil
}

// listed is a VM as `tart list` names it.
type listed struct {
	Name  string
	State string
}

// described is a VM as `tart get` describes it: its cores, its memory in MB, its disk in GB.
type described struct {
	CPU    int
	Memory int
	Disk   int
	State  string
}

// Inspect is the VM's state as tart says it (running, stopped and suspended read as Hyper-V's
// Running, Off and Saved), its cores, memory and disk, its owner, and when it runs the address the
// NAT gave it and whether the guest answers a ping there.
func (v *VM) Inspect(ctx context.Context) (hostvm.State, error) {
	// The image's disk is the least a new or recreated VM has; unknown (0) until the image is held.
	_, imageDisk, _ := v.heldImage(ctx)
	exists, err := v.exists(ctx)
	if err != nil || !exists {
		return hostvm.State{ImageDiskGB: imageDisk, Stopped: v.stop().Noted()}, err
	}
	found, err := v.describe(ctx)
	if err != nil {
		return hostvm.State{}, fmt.Errorf("the host VM's state: %w", err)
	}
	state := hostvm.State{
		Exists: true, State: stateWord(found.State),
		CPUCores: found.CPU, MemoryGB: found.Memory / 1024, DiskGB: found.Disk,
		Owner: v.readOwner(), ImageDiskGB: imageDisk, Unfinished: v.making().Unfinished(), Stopped: v.stop().Noted(),
	}
	if state.State == "Running" {
		state.Address = v.address(ctx)
		if state.Address != "" {
			_, err := v.Run.Run(ctx, "", v.Ping, "-c", "1", "-t", "2", state.Address)
			state.GuestReachable = err == nil
		}
	}
	return state, nil
}

// stateWord is tart's state in the words a Windows machine's VM reports.
func stateWord(state string) string {
	switch state {
	case "running":
		return "Running"
	case "stopped":
		return "Off"
	case "suspended":
		return "Saved"
	}
	return state
}

func (v *VM) exists(ctx context.Context) (bool, error) {
	vms, err := v.localVMs(ctx)
	return slices.ContainsFunc(vms, func(vm listed) bool { return vm.Name == v.Name }), err
}

// localVMs are the VMs tart holds, whoever made them.
func (v *VM) localVMs(ctx context.Context) ([]listed, error) {
	output, err := v.Run.Run(ctx, "", v.Tart, "list", "--source", "local", "--format", "json")
	if err != nil {
		return nil, fmt.Errorf("the host VM's state: %w", err)
	}
	var vms []listed
	if err := json.Unmarshal([]byte(strings.TrimSpace(output)), &vms); err != nil {
		return nil, fmt.Errorf("the host VM's state: %q: %w", output, err)
	}
	return vms, nil
}

// address is the guest's address from the NAT's leases; empty when it has none yet.
func (v *VM) address(ctx context.Context) string {
	output, err := v.Run.Run(ctx, "", v.Tart, "ip", v.Name, "--wait", "1")
	if err != nil {
		return ""
	}
	return strings.TrimSpace(output)
}

// Create clones the copy of a VM set up before into the VM for owner, or the image, which it then sets up (setUp),
// gives it settings (its disk only grows from the image's), starts it through its launchd job, waits for the guest's
// agent and runs provisioning's Identity in it as root. Once the script's writes are synced it keeps owner
// beside the VM, and restarts the VM: the script made the desktop user macOS logs in at boot, and installed the host
// agent's daemon, which starts at boot (the script does not start it, so a restart never cuts the
// agent's enrolment short). The script's output, a success's too, goes to Log.
//
// A creation that fails after the clone and before the owner is kept removes the VM, its launchd
// job and any owner file (removeFailedVM): a VM kept with its owner but no agent would be taken for
// this machine's own at the next prepare, and never made again. A creation cut short (the agent
// ended, the Mac lost power) leaves a VM whose making never ended (hostvm.Making), the only kind the next
// prepare replaces; a VM already there with no such note is kept (hostvm.ErrKept), since tart's clone
// would write over it. The error says why it failed, the
// script's output with it. A restart that fails after that keeps the VM: its agent starts at its
// next boot.
func (v *VM) Create(ctx context.Context, provisioning hostvm.Provisioning, settings hostvm.Settings, owner hostvm.Owner) (err error) {
	exists, err := v.exists(ctx)
	if err != nil {
		return err
	}
	if exists && !v.making().Unfinished() {
		return &hostvm.ErrKept{What: "a VM called " + v.Name + " (tart)"}
	}
	if err := v.making().Begin(); err != nil {
		return err
	}
	if v.stop().Noted() {
		// A VM that was stopped and is gone: the new one runs.
		if err := errors.Join(v.setJobEnabled(ctx, true), v.stop().Forget()); err != nil {
			return fmt.Errorf("creating the host VM: %w", err)
		}
	}
	v.stage(hostvm.StageCreate, 0, 0)
	// A job left loaded would start the VM before it has its settings.
	v.stopVM(ctx)
	source, setsUp, err := v.cloneSource(ctx, provisioning)
	if err != nil {
		return err
	}
	provisioned := false
	defer func() {
		if err != nil && !provisioned {
			err = v.removeFailedVM(context.WithoutCancel(ctx), err)
		}
	}()
	// madeCopy: the VM is made of the copy, or kept it from its set-up. Its guest answering proves the copy good.
	madeCopy := source == v.copyName()
	if setsUp {
		kept, err := v.setUp(ctx, provisioning.SetUp, settings)
		if err != nil {
			return err
		}
		madeCopy = kept
		v.stage(hostvm.StageCreate, 0, 0)
	}
	if err := v.set(ctx, settings); err != nil {
		return fmt.Errorf("creating the host VM: %w", err)
	}
	if err := v.EnsureAutoStart(ctx); err != nil {
		return err
	}
	if err := v.awaitGuest(ctx); err != nil {
		return v.copyAnswersNot(ctx, err, setsUp || source == v.copyName())
	}
	if madeCopy {
		v.answeredCopies.Store(v.copyName(), true)
	}
	output, err := v.Run.Run(ctx, provisioning.Identity, v.Tart, "exec", "-i", v.Name, "/usr/bin/sudo", "-n", "/bin/sh", "-s")
	if err != nil {
		return fmt.Errorf("provisioning the host VM: %w", err)
	}
	v.logf("provisioned the host VM:\n%s", strings.TrimRight(output, "\n"))
	// Restart stops the VM hard: what the script wrote is on the disk first.
	if _, err := v.Run.Run(ctx, "", v.Tart, "exec", v.Name, "/bin/sync"); err != nil {
		return fmt.Errorf("provisioning the host VM: %w", err)
	}
	// Only a provisioned VM is owner's, and whole.
	if err := os.WriteFile(v.ownerPath(), []byte(owner.Notes()+"\n"), 0o600); err != nil {
		return fmt.Errorf("creating the host VM: %w", err)
	}
	provisioned = true
	if err := v.making().End(); err != nil {
		return err
	}
	if err := v.stopAndStart(ctx); err != nil {
		return err
	}
	return v.awaitGuest(ctx)
}

// copyAnswersNot is failure, the guest of a VM made from a set-up's copy that never answered at its first boot, with what
// tart said of the VM, and with the copy removed: every VM made of it would start the same, and the next VM is set up
// again. A copy a VM made of it answered from stays: the silence is this VM's, or a Mac too busy. made says the VM was
// made of the copy, or of the set-up that kept it.
func (v *VM) copyAnswersNot(ctx context.Context, failure error, made bool) error {
	if said := strings.TrimSpace(readTail(v.runLog(), 1500)); said != "" {
		failure = fmt.Errorf("%w; tart run said: %s", failure, said)
	}
	if !made {
		return failure
	}
	if _, answered := v.answeredCopies.Load(v.copyName()); answered {
		return fmt.Errorf("%w (the set-up's copy %s it was made from is kept: a VM made of it answered)", failure, v.copyName())
	}
	v.copying.Lock()
	defer v.copying.Unlock()
	if copied, err := v.holdsCopy(ctx); err != nil || !copied {
		return failure
	}
	if _, err := v.Run.Run(context.WithoutCancel(ctx), "", v.Tart, "delete", v.copyName()); err != nil {
		return fmt.Errorf("%w (and the set-up's copy %s it was made from could not be removed: %w)", failure, v.copyName(), err)
	}
	return fmt.Errorf("%w (the set-up's copy %s it was made from is removed: the next VM is set up again)", failure, v.copyName())
}

// readTail is the last size bytes of the file at path; "" when there is none.
func readTail(path string, size int) string {
	data, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	return tail(string(data), size)
}

// removeFailedVM removes the VM a creation that failed with failure left, its launchd job (which
// launchd would start again at the next login) and any owner file, so the next prepare makes it again. failure is kept; one that could not be removed says so too.
func (v *VM) removeFailedVM(ctx context.Context, failure error) error {
	v.stopVM(ctx)
	_, deleteErr := v.Run.Run(ctx, "", v.Tart, "delete", v.Name)
	removeErr := errors.Join(removeIfThere(v.ownerPath()), removeIfThere(v.jobPath()))
	if deleteErr == nil {
		removeErr = errors.Join(removeErr, v.making().End())
	}
	if deleteErr == nil && removeErr == nil {
		return fmt.Errorf("%w (the VM was removed, to be made again)", failure)
	}
	return fmt.Errorf("%w (and removing the VM it left failed: %w)", failure, errors.Join(deleteErr, removeErr))
}

// removeIfThere removes path; one already gone is no error.
func removeIfThere(path string) error {
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return nil
}

func (v *VM) logf(format string, args ...any) {
	if v.Log != nil {
		v.Log.Printf(format, args...)
	}
}

// set gives the VM settings: its cores and memory, and its disk when that grows it (tart only grows
// a disk).
func (v *VM) set(ctx context.Context, settings hostvm.Settings) error {
	current, err := v.disk(ctx)
	if err != nil {
		return err
	}
	args := []string{"set", v.Name, "--cpu", strconv.Itoa(settings.CPUCores), "--memory", strconv.Itoa(settings.MemoryGB * 1024), "--display", screen}
	if settings.DiskGB > current {
		args = append(args, "--disk-size", strconv.Itoa(settings.DiskGB))
	}
	_, err = v.Run.Run(ctx, "", v.Tart, args...)
	return err
}

// disk is the size of the VM's disk, in GB.
func (v *VM) disk(ctx context.Context) (int, error) {
	found, err := v.describe(ctx)
	if err != nil {
		return 0, fmt.Errorf("the host VM's disk: %w", err)
	}
	return found.Disk, nil
}

func (v *VM) describe(ctx context.Context) (described, error) {
	var found described
	output, err := v.Run.Run(ctx, "", v.Tart, "get", v.Name, "--format", "json")
	if err != nil {
		return found, err
	}
	if err := json.Unmarshal([]byte(strings.TrimSpace(output)), &found); err != nil {
		return found, fmt.Errorf("%q: %w", output, err)
	}
	return found, nil
}

// awaitGuest waits until the guest's agent runs a command, at most GuestWait.
func (v *VM) awaitGuest(ctx context.Context) error {
	deadline := time.Now().Add(v.GuestWait)
	for {
		err := v.inGuest(ctx, "/usr/bin/true")
		if err == nil {
			return nil
		}
		if !time.Now().Before(deadline) || ctx.Err() != nil {
			return fmt.Errorf("the host VM's guest never answered: %w", err)
		}
		v.Sleep(5 * time.Second)
	}
}

func (v *VM) stage(name string, done, total int64) {
	if v.Stage != nil {
		v.Stage(name, done, total)
	}
}

// inGuest runs a short command in the guest, at most AnswerWithin.
func (v *VM) inGuest(ctx context.Context, args ...string) error {
	ctx, cancel := context.WithTimeout(ctx, v.AnswerWithin)
	defer cancel()
	_, err := v.Run.Run(ctx, "", v.Tart, append([]string{"exec", v.Name}, args...)...)
	return err
}

// Restart has the guest shut down, when it still answers, and starts the VM again. tart has no clean stop of its
// own, so the guest is told, and given a minute to end what runs in it before the VM is stopped.
func (v *VM) Restart(ctx context.Context) error {
	v.shutDownGuest(ctx)
	return v.stopAndStart(ctx)
}

func (v *VM) shutDownGuest(ctx context.Context) {
	if v.inGuest(ctx, "/bin/sync") == nil {
		_ = v.inGuest(ctx, "/usr/bin/sudo", "-n", "/sbin/shutdown", "-h", "now")
		for wait := 0; wait < 12 && v.inGuest(ctx, "/usr/bin/true") == nil; wait++ {
			v.Sleep(5 * time.Second)
		}
		// Its agent ends before its disks are closed.
		v.Sleep(5 * time.Second)
	}
}

// Stop has the guest shut down, when it still answers, and has launchd leave the VM's job alone, so it does not start
// the VM again, at the next login either. One that could not be stopped is given back to launchd.
func (v *VM) Stop(ctx context.Context) error {
	if err := v.setJobEnabled(ctx, false); err != nil {
		return fmt.Errorf("stopping the host VM: %w", err)
	}
	v.shutDownGuest(ctx)
	v.stopVM(ctx)
	found, err := v.describe(ctx)
	if err == nil && stateWord(found.State) == "Running" {
		err = errors.New("it still runs")
	}
	if err != nil {
		return errors.Join(fmt.Errorf("stopping the host VM: %w", err), v.setJobEnabled(context.WithoutCancel(ctx), true))
	}
	return v.stop().Note()
}

// Start starts a VM that was stopped, and has launchd keep it running again.
func (v *VM) Start(ctx context.Context) error {
	if err := v.setJobEnabled(ctx, true); err != nil {
		return fmt.Errorf("starting the host VM: %w", err)
	}
	if err := v.EnsureAutoStart(ctx); err != nil {
		return err
	}
	return v.stop().Forget()
}

// setJobEnabled says whether launchd may load the VM's job, which it remembers across logins.
func (v *VM) setJobEnabled(ctx context.Context, enabled bool) error {
	verb := "disable"
	if enabled {
		verb = "enable"
	}
	_, err := v.Run.Run(ctx, "", v.Launchctl, verb, v.domain()+"/"+v.label())
	return err
}

// stopAndStart stops the VM's job, and with it the VM, and starts it again.
func (v *VM) stopAndStart(ctx context.Context) error {
	v.stopVM(ctx)
	// A VM made before it had a screen of its own gets it here; one that cannot is restarted as it is.
	_, _ = v.Run.Run(ctx, "", v.Tart, "set", v.Name, "--display", screen)
	if err := v.writeJob(); err != nil {
		return fmt.Errorf("restarting the host VM: %w", err)
	}
	if err := v.startJob(ctx); err != nil {
		return fmt.Errorf("restarting the host VM: %w", err)
	}
	return nil
}

// SetOwner writes owner beside the VM: one an earlier pairing made, which Symphony says is this one's. It
// is whole then.
func (v *VM) SetOwner(_ context.Context, owner hostvm.Owner) error {
	if err := os.WriteFile(v.ownerPath(), []byte(owner.Notes()+"\n"), 0o600); err != nil {
		return fmt.Errorf("the host VM's owner: %w", err)
	}
	return v.Finished()
}

// platformUUID is the Mac's hardware UUID in ioreg's answer.
var platformUUID = regexp.MustCompile(`"IOPlatformUUID" = "([^"]+)"`)

// Hardware is which Mac this is: its hardware UUID.
func (v *VM) Hardware(ctx context.Context) (string, error) {
	output, err := v.Run.Run(ctx, "", "/usr/sbin/ioreg", "-rd1", "-c", "IOPlatformExpertDevice")
	if err != nil {
		return "", fmt.Errorf("the machine's hardware: %w", err)
	}
	found := platformUUID.FindStringSubmatch(output)
	if found == nil {
		return "", fmt.Errorf("the machine's hardware: ioreg names no IOPlatformUUID")
	}
	return hostvm.HardwareID(found[1]), nil
}

// Finished says the VM is whole, whatever a making that was cut short left noted.
func (v *VM) Finished() error { return v.making().End() }

func (v *VM) making() hostvm.Making { return hostvm.MakingIn(v.Dir, v.Name) }

func (v *VM) stop() hostvm.Stop { return hostvm.StopIn(v.Dir, v.Name) }

// Recreate removes the VM and its owner file, whatever it holds, and creates it again with provisioning and
// settings for owner. Its caller has Symphony's yes (agent.recreate), asked right before.
func (v *VM) Recreate(ctx context.Context, provisioning hostvm.Provisioning, settings hostvm.Settings, owner hostvm.Owner) error {
	if err := v.making().Begin(); err != nil {
		return err
	}
	v.stopVM(ctx)
	exists, err := v.exists(ctx)
	if err != nil {
		return err
	}
	if exists {
		if _, err := v.Run.Run(ctx, "", v.Tart, "delete", v.Name); err != nil {
			return fmt.Errorf("removing the host VM: %w", err)
		}
	}
	if err := os.Remove(v.ownerPath()); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("removing the host VM: %w", err)
	}
	return v.Create(ctx, provisioning, settings, owner)
}

// Delete stops the VM and removes it, its launchd job and its files here. The set-up's copy stays, for the Mac's others.
func (v *VM) Delete(ctx context.Context) error {
	v.stopVM(ctx)
	exists, err := v.exists(ctx)
	if err != nil {
		return err
	}
	if exists {
		if _, err := v.Run.Run(ctx, "", v.Tart, "delete", v.Name); err != nil {
			return fmt.Errorf("deleting the host VM: %w", err)
		}
	}
	if v.stop().Noted() {
		// launchd keeps the word of a stop by the job's label, which a later VM of the name has.
		if err := v.setJobEnabled(ctx, true); err != nil {
			return fmt.Errorf("deleting the host VM: %w", err)
		}
	}
	if err := errors.Join(removeIfThere(v.jobPath()), hostvm.RemoveFiles(v.Dir, v.Name, v.ownerPath(), v.runLog())); err != nil {
		return fmt.Errorf("deleting the host VM: %w", err)
	}
	return nil
}

// Reconfigure gives the VM settings: it stops the VM, sets its cores and memory, grows its disk when
// settings' is larger, and starts it again, whatever failed on the way. A disk smaller than the VM's
// is refused before anything is touched (hostvm.ErrDiskShrink). Once the VM runs, a grown disk is
// given to the guest's file system (its APFS container takes the free space), as cloud-init's
// growpart does on a Linux VM; a guest that does not answer keeps it for the next time.
func (v *VM) Reconfigure(ctx context.Context, settings hostvm.Settings) error {
	size, err := v.disk(ctx)
	if err != nil {
		return err
	}
	if settings.DiskGB < size {
		return fmt.Errorf("reconfiguring the host VM: %w (%d GB now)", hostvm.ErrDiskShrink, size)
	}
	v.stopVM(ctx)
	setErr := v.set(ctx, settings)
	startErr := v.startJob(ctx)
	if setErr != nil {
		return fmt.Errorf("reconfiguring the host VM: %w", setErr)
	}
	if startErr != nil {
		return fmt.Errorf("reconfiguring the host VM: %w", startErr)
	}
	if settings.DiskGB > size && v.awaitGuest(ctx) == nil {
		growing, cancel := context.WithTimeout(ctx, growWithin)
		defer cancel()
		_, _ = v.Run.Run(growing, growDisk, v.Tart, "exec", "-i", v.Name, "/usr/bin/sudo", "-n", "/bin/sh", "-s")
	}
	return nil
}

// growWithin is how long the guest has to take a grown disk: it repairs the disk first.
const growWithin = 10 * time.Minute

// growDisk gives the guest's APFS container the disk's free space (tart's FAQ).
const growDisk = `yes | diskutil repairDisk disk0 >/dev/null 2>&1 || true
diskutil apfs resizeContainer disk0s2 0
`

// RemoveSeed has nothing to remove: the provisioning script reached the guest on standard input.
func (v *VM) RemoveSeed(context.Context) error { return nil }

// stopVM unloads the VM's job, which stops its `tart run`, and stops the VM should it still run.
// Either may have nothing to stop.
func (v *VM) stopVM(ctx context.Context) {
	_, _ = v.Run.Run(ctx, "", v.Launchctl, "bootout", v.domain()+"/"+v.label())
	_, _ = v.Run.Run(ctx, "", v.Tart, "stop", v.Name)
}

func (v *VM) startJob(ctx context.Context) error {
	_, err := v.Run.Run(ctx, "", v.Launchctl, "bootstrap", v.domain(), v.jobPath())
	return err
}

func (v *VM) jobLoaded(ctx context.Context) bool {
	_, err := v.Run.Run(ctx, "", v.Launchctl, "print", v.domain()+"/"+v.label())
	return err == nil
}

// writeJob writes the VM's launchd job: tart running the VM (RunCommand), kept alive and started at
// load, its output in Dir.
func (v *VM) writeJob() error {
	return v.writeJobText(Job(v.Tart, v.Name, v.label(), v.runLog()))
}

func (v *VM) runLog() string { return filepath.Join(v.Dir, "tart-run.log") }

func (v *VM) writeJobText(text string) error {
	if err := os.MkdirAll(v.LaunchAgents, 0o755); err != nil {
		return err
	}
	return os.WriteFile(v.jobPath(), []byte(text), 0o644)
}

// RunCommand starts the command that runs a VM of Symphony's with tart, for its options and the VM's name to follow: with
// no window, and with no sound passed to the Mac. A guest's sound device plays through the Mac's own, and one sound
// played in the guest (an app's alert in a UI test) can then hold the guest's audio daemon, and every program waiting on
// it, for minutes. No VM of Symphony's has a use for sound, so none is given that way out.
func RunCommand(tartPath string) []string {
	return []string{tartPath, "run", "--no-graphics", "--no-audio"}
}

// Job is the launchd job called label that runs the VM name with tart, its output going to log. It gives way to what the
// person does on the Mac (Nice).
func Job(tartPath, name, label, log string) string {
	return jobText(append(RunCommand(tartPath), name), label, log, true)
}

func jobText(command []string, label, log string, keptAlive bool) string {
	var arguments strings.Builder
	for _, value := range command {
		arguments.WriteString("\t\t<string>" + escape(value) + "</string>\n")
	}
	return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>` + label + `</string>
	<key>ProgramArguments</key>
	<array>
` + arguments.String() + `	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<` + strconv.FormatBool(keptAlive) + `/>
	<key>Nice</key>
	<integer>10</integer>
	<key>StandardOutPath</key>
	<string>` + escape(log) + `</string>
	<key>StandardErrorPath</key>
	<string>` + escape(log) + `</string>
</dict>
</plist>
`
}

// escape is text inside a plist's XML.
func escape(text string) string {
	return strings.NewReplacer("&", "&amp;", "<", "&lt;", ">", "&gt;").Replace(text)
}

func (v *VM) domain() string { return "gui/" + strconv.Itoa(v.UID) }

func (v *VM) label() string {
	if v.Name == hostvm.FirstName {
		return Label
	}
	return Label + "." + v.Name
}

func (v *VM) jobPath() string { return filepath.Join(v.LaunchAgents, v.label()+".plist") }

func (v *VM) ownerPath() string { return filepath.Join(v.Dir, v.Name+".owner") }

// readOwner is the enrolment the VM was made for; zero when the file names none.
func (v *VM) readOwner() hostvm.Owner {
	data, _ := os.ReadFile(v.ownerPath())
	return hostvm.ParseOwner(string(data))
}
