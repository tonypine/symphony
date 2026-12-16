//go:build !windows

package macuser

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/capacity"
	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

// An adapter that needs no desktop (android-appium) runs as the ticket's own sandbox user, in that
// user's launchd domain, from the host's adapter cache: it starts the Android emulator, which runs
// on Hypervisor.framework, and the emulator lives as long as the session (below; Remove also ends
// every process of the user). It runs outside the sandbox's Seatbelt profile, which denies the hypervisor, with
// the same allow-listed environment as a desktop session's adapter: no proxy and no credential,
// its HOME the sandbox's home, where it keeps the emulator's state.
//
// Every sandbox user on a Mac shares its loopback, and an adb server attaches every emulator it finds
// on 127.0.0.1:5555-5585, so two tickets' emulators would reach each other. A Mac therefore runs one
// Android session at a time. Launching an adapter that requires the emulator marks its sandbox
// (androidMarker, in the sandbox's root-only state folder), and only once the adapter has started.
// While that session lives, another ticket's launch is refused (two tickets may both pass
// placement before the next report) and Capabilities offers no android-emulator. When the
// ticket's last Android session ends (closed, its adapter exited, its relay ended), the sandbox
// user's emulator is stopped and the mark goes, so hvf is offered again and the same ticket's next
// run qualifies. At start the agent sweeps every mark no live session holds (SweepAndroidMarks):
// a restart or a removal that failed halfway never leaves the Mac blocked.

// DefaultAndroidSDK is where the host's provisioning installs the Android SDK: its emulator,
// platform tools and one system image.
const DefaultAndroidSDK = "/opt/symphony/android-sdk"

// stopGrace is how long an adapter whose stdin closed has to end before its process group is killed.
const stopGrace = 5 * time.Second

// androidMarker, in a sandbox's state folder, says the sandbox holds the Mac's Android emulator.
const androidMarker = "android-emulator"

// androidEmulatorProbe reads the Mac's Hypervisor.framework and the SDK's emulator (Capabilities).
func androidEmulatorProbe(sdk string) capacity.AndroidEmulatorProbe {
	return capacity.AndroidEmulatorProbe{
		HypervisorSupport: func() (string, error) {
			output, err := exec.Command("/usr/sbin/sysctl", "-n", "kern.hv_support").Output()
			return string(output), err
		},
		Emulator: filepath.Join(sdk, "emulator", "emulator"),
	}
}

// sessionLauncher runs one ticket's adapters: on the desktop when the adapter requires it
// (capabilities.json, requires.desktop), else as the ticket's sandbox user.
type sessionLauncher struct {
	driver *Driver
	ticket string
}

func (l sessionLauncher) Launch(ctx context.Context, folder string, session uisession.Request) (uisession.Process, error) {
	if filepath.Dir(folder) != filepath.Clean(l.driver.AdapterRoot) {
		return nil, fmt.Errorf("%s is not an adapter in the cache", folder)
	}
	requires, err := adapterRequires(folder)
	if err != nil {
		return nil, err
	}
	if _, desktop := requires[CapabilityDesktop]; desktop {
		return desktopLauncher(l).Launch(ctx, folder, session)
	}
	_, emulator := requires[capacity.CapabilityAndroidEmulator]
	return l.launchAsSandboxUser(ctx, folder, session, emulator)
}

// adapterRequires reads the host capabilities the adapter's capabilities.json requires.
func adapterRequires(folder string) (map[string]json.RawMessage, error) {
	data, err := os.ReadFile(filepath.Join(folder, "capabilities.json"))
	if err != nil {
		return nil, fmt.Errorf("the adapter's capabilities.json: %w", err)
	}
	var declared struct {
		Requires map[string]json.RawMessage `json:"requires"`
	}
	if err := json.Unmarshal(data, &declared); err != nil {
		return nil, fmt.Errorf("the adapter's capabilities.json: %w", err)
	}
	return declared.Requires, nil
}

// androidHolder is the ticket whose sandbox holds the Mac's Android emulator, or "".
func (d *Driver) androidHolder() string {
	marks, _ := filepath.Glob(filepath.Join(d.StateRoot, "*", androidMarker))
	if len(marks) == 0 {
		return ""
	}
	return filepath.Base(filepath.Dir(marks[0]))
}

func (d *Driver) androidMark(ticket string) string {
	return filepath.Join(d.stateDir(ticket), androidMarker)
}

// startAndroidSession starts an emulator adapter for ticket while it may hold the Mac's emulator:
// refused while another ticket's session lives; a mark no session holds is swept first. The mark
// is written only once start succeeded, and the session is counted until its process ends.
func (d *Driver) startAndroidSession(ticket string, start func() (*userProcess, error)) (*userProcess, error) {
	d.androidMu.Lock()
	defer d.androidMu.Unlock()
	if holder := d.androidHolder(); holder != "" && holder != ticket {
		if d.androidSessions[holder] > 0 {
			return nil, fmt.Errorf("%s: sandbox %s holds this Mac's emulator; a Mac runs one Android session at a time", capacity.CapabilityAndroidEmulator, holder)
		}
		// A mark no session holds is of an emulator that would not end, or that a dead agent left.
		if err := d.releaseAndroid(holder); err != nil {
			return nil, fmt.Errorf("%s: sandbox %s's emulator still holds it: %w", capacity.CapabilityAndroidEmulator, holder, err)
		}
	}
	process, err := start()
	if err != nil {
		return nil, err
	}
	if err := os.WriteFile(d.androidMark(ticket), nil, 0o600); err != nil {
		close(process.started)
		_ = process.Stop()
		return nil, fmt.Errorf("marking the sandbox's emulator: %w", err)
	}
	if d.androidSessions == nil {
		d.androidSessions = map[string]int{}
	}
	d.androidSessions[ticket]++
	process.onExit = func() error { return d.endAndroidSession(ticket) }
	process.endAgain = func() error { return d.endEmulatorAgain(ticket) }
	close(process.started)
	return process, nil
}

// endAndroidSession counts one of ticket's Android sessions out; after its last, the sandbox
// user's emulator is stopped and the mark released. An emulator that would not end keeps the mark,
// and is named.
func (d *Driver) endAndroidSession(ticket string) error {
	d.androidMu.Lock()
	defer d.androidMu.Unlock()
	d.androidSessions[ticket]--
	if d.androidSessions[ticket] > 0 {
		return nil
	}
	delete(d.androidSessions, ticket)
	return d.releaseAndroid(ticket)
}

// endEmulatorAgain tries once more what the end of ticket's last Android session could not do, unless a
// later session of the ticket holds the emulator.
func (d *Driver) endEmulatorAgain(ticket string) error {
	d.androidMu.Lock()
	defer d.androidMu.Unlock()
	if d.androidSessions[ticket] > 0 {
		return nil
	}
	return d.releaseAndroid(ticket)
}

// releaseAndroid stops the sandbox user's emulator, then gives its mark back; an emulator that still
// runs keeps the mark. The caller holds androidMu.
func (d *Driver) releaseAndroid(ticket string) error {
	if err := d.stopEmulator(ticket); err != nil {
		if d.Log != nil {
			d.Log.Printf("stopping %s's emulator: %v", ticket, err)
		}
		return err
	}
	_ = os.Remove(d.androidMark(ticket))
	return nil
}

// stopEmulator kills the sandbox user's processes run from the SDK's emulator folder (the
// emulator and its QEMU), which the adapter started apart from itself, and checks they are gone.
func (d *Driver) stopEmulator(ticket string) error {
	ctx, cancel := context.WithTimeout(context.Background(), controlTimeout)
	defer cancel()
	user, found, err := d.lookup(ctx, userName(ticket))
	if err != nil {
		return uisession.NotChecked{Why: err.Error()}
	}
	if !found {
		return nil
	}
	return d.killUserProcesses(ctx, user, filepath.Join(d.AndroidSDK, "emulator")+"/")
}

// SweepAndroidMarks clears, at the agent's start and before it reports, every Android mark no live
// session holds or whose sandbox user is gone, stopping that sandbox's emulator.
func (d *Driver) SweepAndroidMarks(ctx context.Context) {
	d.androidMu.Lock()
	defer d.androidMu.Unlock()
	marks, _ := filepath.Glob(filepath.Join(d.StateRoot, "*", androidMarker))
	for _, mark := range marks {
		ticket := filepath.Base(filepath.Dir(mark))
		if d.androidSessions[ticket] > 0 {
			if _, found, err := d.lookup(ctx, userName(ticket)); err != nil || found {
				continue
			}
		}
		// One that would not end keeps its mark, logged: the next Android session tries again.
		_ = d.releaseAndroid(ticket)
	}
}

// launchAsSandboxUser runs the adapter as the ticket's user, writing its evidence to
// session.EvidenceDir on the host (its pass's folder, made the user's). An adapter that runs the
// emulator first takes the Mac's one Android session for the ticket.
func (l sessionLauncher) launchAsSandboxUser(ctx context.Context, folder string, session uisession.Request, emulator bool) (uisession.Process, error) {
	d := l.driver
	lookupCtx, cancel := context.WithTimeout(ctx, controlTimeout)
	defer cancel()
	user, found, err := d.lookup(lookupCtx, userName(l.ticket))
	if err != nil {
		return nil, err
	}
	if !found {
		return nil, fmt.Errorf("sandbox %s has no user", l.ticket)
	}
	if err := d.evidenceFolder(lookupCtx, session.EvidenceDir, user); err != nil {
		return nil, fmt.Errorf("the session's evidence folder: %w", err)
	}
	start := func() (*userProcess, error) { return l.startAsUser(folder, session, user) }
	var process *userProcess
	if emulator {
		process, err = d.startAndroidSession(l.ticket, start)
	} else if process, err = start(); err == nil {
		close(process.started)
	}
	if err != nil {
		return nil, err
	}
	return process, nil
}

// startAsUser starts the adapter as user, in its own process group.
func (l sessionLauncher) startAsUser(folder string, session uisession.Request, user account) (*userProcess, error) {
	d := l.driver
	argv := append([]string{"asuser", user.uid}, d.AsUser...)
	argv = append(argv, user.uid, user.gid, "--", filepath.Join(folder, "bin", "adapter"))
	home := d.home(l.ticket)
	mark := uisession.SessionMark + "=" + uisession.NewSessionMark()
	hiddenBefore := d.hiddenProcesses(user)
	// Not tied to ctx: the adapter lives as long as its session, past the request that opened it.
	command := exec.Command(d.Tools.Launchctl, argv...)
	command.Dir = folder
	command.Env = append(d.adapterEnvironment(home, session.EvidenceDir, d.androidSDKPath()...), append(temporaryEnv(filepath.Join(home, ".tmp")), mark)...)
	command.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	stdout, err := uisession.NewAdapterOutput(command)
	if err != nil {
		return nil, err
	}
	stdin, err := command.StdinPipe()
	if err != nil {
		stdout.Started(err)
		return nil, err
	}
	stderr := &uisession.Tail{}
	command.Stderr = stderr
	// The emulator the adapter starts, in a session of its own, may keep its stderr open past its
	// end: Wait reads it that long at most.
	command.WaitDelay = stderrDrainGrace
	err = command.Start()
	stdout.Started(err)
	if err != nil {
		return nil, err
	}
	process := &userProcess{command: command, stdin: stdin, stdout: stdout.Reader(), stderr: stderr, done: make(chan struct{}), started: make(chan struct{})}
	process.endMarked = func() error { return d.endMarkedProcesses(user, mark, hiddenBefore) }
	go func() {
		err := command.Wait()
		stdout.Ended()
		// onExit is set, if at all, before started closes.
		<-process.started
		process.leftError = process.endMarked()
		if process.onExit != nil {
			process.leftError = errors.Join(process.leftError, process.onExit())
		}
		process.waitErr = err
		close(process.done)
	}()
	return process, nil
}

// androidSDKPath is the SDK's platform tools and emulator, put on an adapter's PATH so it finds
// adb and the emulator (and the SDK from them).
func (d *Driver) androidSDKPath() []string {
	return []string{filepath.Join(d.AndroidSDK, "platform-tools"), filepath.Join(d.AndroidSDK, "emulator")}
}

// stderrDrainGrace is how long an adapter's stderr is read past its end.
const stderrDrainGrace = time.Second

// userProcess is an adapter running as a sandbox user, in a process group of its own.
type userProcess struct {
	command *exec.Cmd
	stdin   io.WriteCloser
	stdout  io.Reader
	stderr  *uisession.Tail
	done    chan struct{}
	waitErr error
	// started closes once the launcher has set onExit, which runs as the process ends.
	started chan struct{}
	onExit  func() error
	// leftError is what onExit could not end, and endAgain how Stop, called again, tries it once more.
	leftError error
	endAgain  func() error
	// endMarked ends what the adapter started wherever it put itself: a browser, detached.
	endMarked func() error
}

func (p *userProcess) Stdin() io.WriteCloser { return p.stdin }
func (p *userProcess) Stdout() io.Reader     { return p.stdout }
func (p *userProcess) Wait() error           { <-p.done; return p.waitErr }
func (p *userProcess) Stderr() string        { return p.stderr.String() }

// Stop closes the adapter's stdin, which ends a protocol session, and waits a moment; then kills
// its process group. The emulator it started in a session of its own is onExit's to stop: Stop
// answers what it could not end.
func (p *userProcess) Stop() error {
	select {
	case <-p.done:
		if p.leftError != nil {
			p.leftError = p.endMarked()
			if p.endAgain != nil {
				p.leftError = errors.Join(p.leftError, p.endAgain())
			}
		}
		return p.leftError
	default:
	}
	_ = p.stdin.Close()
	select {
	case <-p.done:
		return p.leftError
	case <-time.After(stopGrace):
	}
	_ = syscall.Kill(-p.command.Process.Pid, syscall.SIGKILL)
	<-p.done
	return p.leftError
}
