//go:build !windows

package desktop

import (
	"bytes"
	"context"
	"errors"
	"log"
	"os"
	"os/exec"
	osuser "os/user"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

func TestEachListedPidBecomesAProcessAtTheKernelsExecPathLeavingOutTheAgentAndTheEnded(t *testing.T) {
	pids := parsePIDs("  101\n  202\n  303\n  404\nnot a pid\n\n")
	paths := map[int]string{
		101: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder",
		202: "/tmp/qa/Symphony QA.app/Contents/MacOS/Symphony",
		303: "/Users/sym-1/agent",
	}
	pathOf := func(pid int) (string, error) {
		if path, found := paths[pid]; found {
			return path, nil
		}
		return "", errors.New("no such process")
	}
	want := []Process{
		{PID: 101, Path: paths[101]},
		{PID: 202, Path: paths[202]},
	}
	if got := processesOf(pids, 303, pathOf); !reflect.DeepEqual(got, want) {
		t.Fatalf("resolved %v, want %v", got, want)
	}
}

func TestAnExecPathIsJudgedCleanedAndAbsolute(t *testing.T) {
	gone := func(string) (string, error) { return "", errors.New("no such file") }
	path, err := resolvedExecPath("/System/../tmp/x", gone)
	if err != nil || path != "/tmp/x" {
		t.Fatalf("a deleted /System/../tmp/x resolved to %q, %v", path, err)
	}
	if systemExecutable(path) {
		t.Fatal("/System/../tmp/x passed as a system executable")
	}
	linked := func(string) (string, error) { return "/Users/sym-1/app", nil }
	if path, err := resolvedExecPath("/usr/bin/link", linked); err != nil || path != "/Users/sym-1/app" {
		t.Fatalf("a link resolved to %q, %v", path, err)
	}
	for _, relative := range []string{"tmp/x", "./x", "../System/x"} {
		if path, err := resolvedExecPath(relative, linked); err == nil {
			t.Fatalf("relative %q resolved to %q", relative, path)
		}
	}
}

func TestTheLoginSessionsProcessesAreNotLeftovers(t *testing.T) {
	processes := []Process{
		{PID: 1, Path: "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"},
		{PID: 2, Path: "/usr/libexec/trustd"},
		{PID: 3, Path: "/Library/Apple/System/Library/CoreServices/XProtect.app/Contents/MacOS/XProtect"},
		{PID: 4, Path: "/Users/sym-1/build/Symphony.app/Contents/MacOS/Symphony"},
		{PID: 5, Path: "/opt/symphony/wda-mac/1.0/WebDriverAgentRunner-Runner.app/Contents/MacOS/WebDriverAgentRunner-Runner"},
		{PID: 6, Path: "/usr/local/bin/redis-server"},
	}
	if got := leftovers(processes); !reflect.DeepEqual(got, processes[3:]) {
		t.Fatalf("leftovers %v", got)
	}
}

// desktopProcesses is a desktop user's processes that end at TERM unless stubborn, and at KILL.
type desktopProcesses struct {
	mu       sync.Mutex
	running  map[int]string
	stubborn map[int]bool
	signals  []string
	// lockFree answers whether the desktop lock is free, at each signal.
	lockFree func() bool
	freeAt   []bool
}

func (p *desktopProcesses) list(context.Context) ([]Process, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	var processes []Process
	for pid := 1; pid <= 10; pid++ {
		if path, ok := p.running[pid]; ok {
			processes = append(processes, Process{PID: pid, Path: path})
		}
	}
	return processes, nil
}

func (p *desktopProcesses) signal(pid int, signal syscall.Signal) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.signals = append(p.signals, signal.String()+" "+p.running[pid])
	if p.lockFree != nil {
		p.freeAt = append(p.freeAt, p.lockFree())
	}
	if signal == syscall.SIGKILL || !p.stubborn[pid] {
		delete(p.running, pid)
	}
	return nil
}

func TestAPassEndsTheDesktopUsersLeftoversWhenItTakesTheDesktopAndBeforeItGivesItBack(t *testing.T) {
	sessions := newSessions(t, "symphony-desktop")
	sessions.LeftoverGrace = 300 * time.Millisecond
	processes := &desktopProcesses{running: map[int]string{1: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder", 2: "/tmp/earlier/App.app/Contents/MacOS/App"}}
	sessions.Processes, sessions.Signal = processes.list, processes.signal

	session, err := sessions.Start(context.Background(), echoing("pass-1"))
	if err != nil {
		t.Fatal(err)
	}
	processes.mu.Lock()
	if want := []string{"terminated /tmp/earlier/App.app/Contents/MacOS/App"}; !reflect.DeepEqual(processes.signals, want) {
		t.Fatalf("at the take, signals %v, want %v", processes.signals, want)
	}
	// The pass's app, opened through Launch Services, outside the adapter's group, ignores TERM.
	processes.running[3] = "/Users/sym-1/build/Symphony.app/Contents/MacOS/Symphony"
	processes.stubborn = map[int]bool{3: true}
	processes.signals = nil
	processes.lockFree = func() bool {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Millisecond)
		defer cancel()
		release, err := (&Lock{Path: sessions.Lock.Path, Holder: "probe"}).Take(ctx, manifest.DesktopTurn{})
		if err != nil {
			return false
		}
		release()
		return true
	}
	processes.mu.Unlock()

	if err := session.Close(); err != nil {
		t.Fatal(err)
	}
	// The lock is given back once the pass's last session has ended.
	next, free := startsWithin(t, sessions, "pass-2", 5*time.Second)
	if !free {
		t.Fatal("the lock was never given back")
	}
	processes.mu.Lock()
	defer processes.mu.Unlock()
	if !reflect.DeepEqual(processes.freeAt, []bool{false, false}) {
		t.Fatalf("the lock was free while the leftovers ended: %v", processes.freeAt)
	}
	want := []string{"terminated /Users/sym-1/build/Symphony.app/Contents/MacOS/Symphony", "killed /Users/sym-1/build/Symphony.app/Contents/MacOS/Symphony"}
	if !reflect.DeepEqual(processes.signals, want) {
		t.Fatalf("at the release, signals %v, want %v", processes.signals, want)
	}
	if _, finder := processes.running[1]; !finder {
		t.Fatal("the login session's Finder was ended")
	}
	processes.lockFree = nil
	processes.mu.Unlock()
	_ = next.Close()
	// The second pass gives the lock back too, after its own sweep.
	if _, free := startsWithin(t, sessions, "pass-3", 5*time.Second); !free {
		t.Fatal("the second pass never gave the lock back")
	}
	processes.mu.Lock()
}

func TestWithoutAProcessListAPassEndsNothing(t *testing.T) {
	signalled := false
	sessions := newSessions(t, "symphony-desktop")
	sessions.Signal = func(int, syscall.Signal) error { signalled = true; return nil }
	session, err := sessions.Start(context.Background(), echoing("pass-1"))
	if err != nil {
		t.Fatal(err)
	}
	_ = session.Close()
	if signalled {
		t.Fatal("a pass with no process list signalled a process")
	}
}

// lockedBuffer is a log read while the sweeps still write it.
type lockedBuffer struct {
	mu   sync.Mutex
	data bytes.Buffer
}

func (b *lockedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.data.Write(p)
}

func (b *lockedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.data.String()
}

// quickSweeps makes the sweeps' waits short for the test.
func quickSweeps(t *testing.T) {
	t.Helper()
	within, again, poll := killedWithin, sweepAgainEvery, leftoverPoll
	killedWithin, sweepAgainEvery, leftoverPoll = 60*time.Millisecond, 30*time.Millisecond, 5*time.Millisecond
	t.Cleanup(func() { killedWithin, sweepAgainEvery, leftoverPoll = within, again, poll })
}

// A pass whose app outlives its KILL keeps the desktop, named to the pass, to the next one and to a
// desktop job; the desktop is given back once the app is gone.
func TestAProcessThatWillNotDieKeepsTheDesktopAndIsNamedUntilItIsGone(t *testing.T) {
	quickSweeps(t)
	sessions := newSessions(t, "symphony-desktop")
	sessions.LeftoverGrace = 20 * time.Millisecond
	const app = "/Users/sym-1/build/Symphony.app/Contents/MacOS/Symphony"
	var mu sync.Mutex
	running := []Process{}
	sessions.Processes = func(context.Context) ([]Process, error) {
		mu.Lock()
		defer mu.Unlock()
		return slices.Clone(running), nil
	}
	sessions.Signal = func(int, syscall.Signal) error { return syscall.EPERM }
	session, err := sessions.Start(context.Background(), echoing("pass-1"))
	if err != nil {
		t.Fatal(err)
	}
	mu.Lock()
	running = []Process{{PID: 7, Path: app}}
	mu.Unlock()
	_ = session.Close()

	named := "Symphony (pid 7, " + app + ") still running 60ms after SIGKILL; the signal to pid 7 failed: operation not permitted"
	if unchecked, err := sessions.AwaitEnd(context.Background(), "pass-1"); unchecked != "" || err == nil || err.Error() != named {
		t.Fatalf("the pass's end: %q %v", unchecked, err)
	}
	if _, err := sessions.Start(context.Background(), echoing("pass-2")); err == nil || !strings.Contains(err.Error(), "the desktop is still held: "+named) {
		t.Fatalf("the next pass: %v", err)
	}
	jobs := &Jobs{Lock: sessions.Lock}
	if _, err := jobs.Run(context.Background(), Job{Argv: []string{"/usr/bin/true"}, Timeout: time.Second}); err == nil || !strings.Contains(err.Error(), named) {
		t.Fatalf("a desktop job: %v", err)
	}

	mu.Lock()
	running = nil
	mu.Unlock()
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(10 * time.Millisecond) {
		next, err := sessions.Start(context.Background(), echoing("pass-3"))
		if err == nil {
			_ = next.Close()
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("the desktop was never given back: %v", err)
		}
	}
	// Asked once or again, each pass's end is told as it is now: what the first one left is gone.
	for _, pass := range []string{"pass-3", "pass-3", "pass-1"} {
		if unchecked, err := sessions.AwaitEnd(context.Background(), pass); unchecked != "" || err != nil {
			t.Fatalf("%s, which left nothing that still runs: %q %v", pass, unchecked, err)
		}
	}
	if unchecked, err := sessions.AwaitEnd(context.Background(), "pass-9"); err != nil || !strings.Contains(unchecked, "no record of the pass") {
		t.Fatalf("a pass of an agent that died: %q %v", unchecked, err)
	}
}

// What a dead agent's pass left, and would not end, refuses the next pass; the lock is not kept.
func TestALeftoverThatWillNotDieAtTheTakeRefusesThePass(t *testing.T) {
	quickSweeps(t)
	sessions := newSessions(t, "symphony-desktop")
	sessions.LeftoverGrace = 10 * time.Millisecond
	sessions.Processes = func(context.Context) ([]Process, error) { return []Process{{PID: 4, Path: "/tmp/App"}}, nil }
	sessions.Signal = func(int, syscall.Signal) error { return nil }
	if _, err := sessions.Start(context.Background(), echoing("pass-1")); err == nil || !strings.Contains(err.Error(), "App (pid 4, /tmp/App) still running") {
		t.Fatalf("start %v", err)
	}
	release, err := sessions.Lock.Take(context.Background(), manifest.DesktopTurn{})
	if err != nil {
		t.Fatal(err)
	}
	release()
}

// startingAgain is a desktop user whose programs come back under another pid each time they are ended.
type startingAgain struct {
	mu    sync.Mutex
	pids  map[string]int
	ended int
}

func (p *startingAgain) list(context.Context) ([]Process, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	var processes []Process
	for path, pid := range p.pids {
		processes = append(processes, Process{PID: pid, Path: path})
	}
	slices.SortFunc(processes, func(a, b Process) int { return strings.Compare(a.Path, b.Path) })
	return processes, nil
}

func (p *startingAgain) signal(pid int, _ syscall.Signal) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	for path, running := range p.pids {
		if running == pid {
			p.ended++
			p.pids[path] = 100 + p.ended
		}
	}
	return nil
}

func (p *startingAgain) set(pids map[string]int) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.pids = pids
}

// A program that comes back each time it is ended is launchd's only when it did so before the pass
// opened anything, from a place no run writes to. An app of the pass that does is still running: it
// keeps the desktop, named, until it is gone.
func TestAnAppThatComesBackUnderAnotherPidKeepsTheDesktopAndLaunchdsOwnDoesNot(t *testing.T) {
	quickSweeps(t)
	var logged lockedBuffer
	sessions := newSessions(t, "symphony-desktop")
	sessions.LeftoverGrace = 10 * time.Millisecond
	sessions.RunFolders = []string{"/Users/symphony-run-"}
	sessions.Log = log.New(&logged, "", 0)
	processes := &startingAgain{pids: map[string]int{"/opt/agent": 10}}
	sessions.Processes, sessions.Signal = processes.list, processes.signal

	for _, app := range []string{"/Users/symphony-run-SY-1/build/App.app/Contents/MacOS/App", "/Applications/Installed.app/Contents/MacOS/Installed"} {
		processes.set(map[string]int{"/opt/agent": 10})
		pass := "pass of " + app
		session, err := sessions.Start(context.Background(), echoing(pass))
		if err != nil {
			t.Fatal(err)
		}
		processes.set(map[string]int{"/opt/agent": 10, app: 11})
		_ = session.Close()
		if _, err := sessions.AwaitEnd(context.Background(), pass); err == nil || !strings.Contains(err.Error(), app+") still running: started again under another pid") || strings.Contains(err.Error(), "/opt/agent") {
			t.Fatalf("the pass's end: %v", err)
		}
		if _, err := sessions.Start(context.Background(), echoing("next")); err == nil || !strings.Contains(err.Error(), app) {
			t.Fatalf("the next pass: %v", err)
		}
		processes.set(map[string]int{"/opt/agent": 10})
		if _, err := sessions.AwaitEnd(context.Background(), pass); err != nil {
			t.Fatalf("once it is gone: %v", err)
		}
	}
	if !strings.Contains(logged.String(), "start again each time they are ended are left: agent (pid ") {
		t.Fatalf("logged %q", logged.String())
	}

	// What the agent that died left, coming back, refuses the next pass.
	processes.set(map[string]int{"/Users/symphony-run-SY-1/App": 12})
	if _, err := sessions.Start(context.Background(), echoing("after a crash")); err == nil || !strings.Contains(err.Error(), "App (pid ") {
		t.Fatalf("start %v", err)
	}
}

// A desktop user that is a person's is not looked at, and the pass's end says so.
func TestAPassOnAPersonsDesktopIsSaidUncheckedWithWhy(t *testing.T) {
	sessions := newSessions(t, "symphony-desktop")
	sessions.Processes = func(context.Context) ([]Process, error) { return nil, NotSwept{Why: "the user is a person's"} }
	for _, want := range []string{"the user is a person's", notListed} {
		session, err := sessions.Start(context.Background(), echoing(want))
		if err != nil {
			t.Fatal(err)
		}
		_ = session.Close()
		if unchecked, err := sessions.AwaitEnd(context.Background(), want); err != nil || unchecked != want {
			t.Fatalf("%q %v", unchecked, err)
		}
		sessions.Processes = nil
	}
}

// What an agent that died left is ended as the next one starts, and by a desktop job that takes the
// desktop; what will not end refuses the job by name, as it refuses a pass.
func TestWhatADeadAgentLeftIsSweptAtTheStartAndByADesktopJob(t *testing.T) {
	quickSweeps(t)
	sessions := newSessions(t, "symphony-desktop")
	sessions.LeftoverGrace = 10 * time.Millisecond
	processes := &desktopProcesses{running: map[int]string{2: "/tmp/App"}}
	sessions.Processes, sessions.Signal = processes.list, processes.signal
	sessions.SweepAtStart(context.Background())
	if want := []string{"terminated /tmp/App"}; !reflect.DeepEqual(processes.signals, want) {
		t.Fatalf("at the start, signals %v", processes.signals)
	}

	ran := filepath.Join(t.TempDir(), "ran")
	jobs := &Jobs{Lock: sessions.Lock}
	job := Job{Argv: []string{"/usr/bin/touch", ran}, Sweep: sessions.SweepForJob, Timeout: 5 * time.Second}
	processes.running[3] = "/tmp/Other"
	if result, err := jobs.Run(context.Background(), job); err != nil || result.Status != 0 {
		t.Fatalf("%+v %v", result, err)
	}
	if _, left := processes.running[3]; left {
		t.Fatal("the job ran beside a leftover")
	}
	_ = os.Remove(ran)

	stuck := &startingAgain{pids: map[string]int{"/tmp/Stuck": 4}}
	sessions.Processes = stuck.list
	if _, err := jobs.Run(context.Background(), job); err == nil || !strings.Contains(err.Error(), "the desktop is still held: Stuck (pid 4, /tmp/Stuck) still running") {
		t.Fatalf("a job beside a leftover: %v", err)
	}
	if _, err := os.Stat(ran); err == nil {
		t.Fatal("the job ran")
	}

	// At the start it keeps the desktop until it is gone.
	sessions.SweepAtStart(context.Background())
	if _, err := sessions.Start(context.Background(), echoing("pass-1")); err == nil || !strings.Contains(err.Error(), "Stuck (pid 4") {
		t.Fatalf("start %v", err)
	}
	stuck.set(nil)
	for deadline := time.Now().Add(5 * time.Second); sessions.Lock.BlockedBy() != nil; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("the desktop was not given back once nothing held it")
		}
	}
}

// A pass still alive as another agent starts (the agent before it, not gone yet; a QA pass or a CI job of
// another program) holds the desktop lock, so nothing of it is ended: the sweep looks only once it is gone.
func TestAnAgentsStartEndsNothingOfAPassThatStillLives(t *testing.T) {
	processes := &desktopProcesses{}
	before := newSessions(t, "symphony-desktop")
	before.Processes, before.Signal = processes.list, processes.signal
	session, err := before.Start(context.Background(), echoing("pass-1"))
	if err != nil {
		t.Fatal(err)
	}
	processes.mu.Lock()
	processes.running = map[int]string{7: "/tmp/App"}
	processes.mu.Unlock()

	after := newSessions(t, "symphony-desktop")
	after.Lock = &Lock{Path: before.Lock.Path, Holder: "the agent started again"}
	after.Processes, after.Signal = processes.list, processes.signal
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	after.SweepAtStart(ctx)
	processes.mu.Lock()
	signals := slices.Clone(processes.signals)
	processes.mu.Unlock()
	if len(signals) != 0 || after.Lock.BlockedBy() != nil {
		t.Fatalf("a live pass's app was signalled %v, blocked by %v", signals, after.Lock.BlockedBy())
	}

	_ = session.Close()
	release, err := after.Lock.Take(context.Background(), manifest.DesktopTurn{})
	if err != nil {
		t.Fatal(err)
	}
	release()
}

// Processes that cannot be listed cannot be said to be gone: the pass is refused, naming why.
func TestAPassIsRefusedWhileTheLeftoversCannotBeListed(t *testing.T) {
	sessions := newSessions(t, "symphony-desktop")
	sessions.Processes = func(context.Context) ([]Process, error) { return nil, errors.New("ps: operation not permitted") }
	want := "the desktop is still held: the processes of symphony-desktop could not be listed: ps: operation not permitted"
	if _, err := sessions.Start(context.Background(), echoing("pass-1")); err == nil || err.Error() != want {
		t.Fatalf("start %v", err)
	}
}

// The sweep judges a process by the executable the kernel ran, never by its argv[0]: a relative
// argv[0], or one spoofed to a system path, is still swept; a system executable is not, whatever
// its argv[0] says.
func TestUserProcessesNamesTheKernelsExecutableWhateverArgv0Says(t *testing.T) {
	user, err := osuser.Current()
	if err != nil {
		t.Skip(err)
	}
	// ps is setuid root on a Mac, which a Seatbelt sandbox (a Symphony run's) refuses to start.
	if err := exec.Command("ps", "-p", "1", "-o", "pid=").Run(); err != nil {
		t.Skipf("ps does not run here: %v", err)
	}
	folder, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	// The test binary itself sleeps (TestLeftoverHelperSleeps): its argv[0] changes nothing, where
	// a multicall sleep (uutils on Ubuntu) dispatches on it.
	self, err := os.Executable()
	if err != nil {
		t.Skip(err)
	}
	contents, err := os.ReadFile(self)
	if err != nil {
		t.Fatal(err)
	}
	helper := filepath.Join(folder, "helper")
	if err := os.WriteFile(helper, contents, 0o755); err != nil {
		t.Fatal(err)
	}
	relative := started(t, &exec.Cmd{Path: "./helper", Dir: folder, Args: append([]string{"helper"}, helperArgs...)})
	spoofed := started(t, &exec.Cmd{Path: helper, Args: append([]string{"/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder"}, helperArgs...)})
	system := started(t, &exec.Cmd{Path: "/bin/sleep", Args: []string{filepath.Join(folder, "sleep"), "30"}})
	systemSleep, err := filepath.EvalSymlinks("/bin/sleep")
	if err != nil {
		t.Fatal(err)
	}

	processes, err := UserProcesses(user.Username)(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	paths := map[int]string{}
	for _, process := range processes {
		paths[process.PID] = process.Path
	}
	if _, found := paths[os.Getpid()]; found {
		t.Fatal("the agent's own process is listed")
	}
	for _, pid := range []int{relative, spoofed} {
		if paths[pid] != helper {
			t.Fatalf("pid %d resolved to %q, want %q", pid, paths[pid], helper)
		}
	}
	if paths[system] != systemSleep || !systemExecutable(systemSleep) {
		t.Fatalf("the system sleep resolved to %q (/bin/sleep is %q)", paths[system], systemSleep)
	}
	swept := map[int]bool{}
	for _, process := range leftovers(processes) {
		swept[process.PID] = true
	}
	if !swept[relative] || !swept[spoofed] || swept[system] {
		t.Fatalf("swept %v: want %d and %d, not %d", swept, relative, spoofed, system)
	}
}

const leftoverHelperEnv = "SYMPHONY_LEFTOVER_HELPER"

var helperArgs = []string{"-test.run=^TestLeftoverHelperSleeps$"}

// TestLeftoverHelperSleeps is the process the test above starts: it sleeps when asked to.
func TestLeftoverHelperSleeps(t *testing.T) {
	if os.Getenv(leftoverHelperEnv) != "1" {
		t.Skip("only the leftover test's helper process sleeps")
	}
	time.Sleep(30 * time.Second)
}

// started starts command, a helper sleeping, ended with the test.
func started(t *testing.T, command *exec.Cmd) int {
	t.Helper()
	command.Env = append(os.Environ(), leftoverHelperEnv+"=1")
	if err := command.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_ = command.Process.Kill()
		_ = command.Wait()
	})
	return command.Process.Pid
}

// An app that keeps coming back under another pid holds the desktop all along: that is said once, and again
// when another program holds it or nothing does. A pass asks by name all the while.
func TestAHeldDesktopIsSaidByProgramNotByPid(t *testing.T) {
	changes := 0
	lock := &Lock{Path: filepath.Join(t.TempDir(), "lock"), Changed: func() { changes++ }}
	held := func(processes ...Process) {
		lock.Block("", stillRunning(processes, describe(processes)+" still running"))
	}
	for pid := 7; pid < 12; pid++ {
		held(Process{PID: pid, Path: "/tmp/QA"})
	}
	if changes != 1 || !strings.Contains(lock.BlockedBy().Error(), "pid 11") {
		t.Fatalf("said %d times, held by %v", changes, lock.BlockedBy())
	}
	held(Process{PID: 12, Path: "/tmp/QA"}, Process{PID: 13, Path: "/tmp/Other"})
	lock.Unblock()
	lock.Unblock()
	if changes != 3 {
		t.Fatalf("said %d times", changes)
	}
}
