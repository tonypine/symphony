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
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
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
		release, err := (&Lock{Path: sessions.Lock.Path, Holder: "probe"}).Take(ctx)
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

// A listing that fails ends nothing and says why, once a sweep.
func TestASweepWhoseListingFailsEndsNothingAndLogsWhy(t *testing.T) {
	signalled := false
	var logged bytes.Buffer
	sessions := newSessions(t, "symphony-desktop")
	sessions.LeftoverGrace = 50 * time.Millisecond
	sessions.Log = log.New(&logged, "", 0)
	sessions.Processes = func(context.Context) ([]Process, error) { return nil, errors.New("ps: operation not permitted") }
	sessions.Signal = func(int, syscall.Signal) error { signalled = true; return nil }
	session, err := sessions.Start(context.Background(), echoing("pass-1"))
	if err != nil {
		t.Fatal(err)
	}
	_ = session.Close()
	if _, free := startsWithin(t, sessions, "pass-2", 5*time.Second); !free {
		t.Fatal("the lock was never given back")
	}
	line := "desktop: the leftover processes of symphony-desktop are left as they are: listing them failed: ps: operation not permitted\n"
	if signalled || logged.String() == "" || strings.Count(logged.String(), line) < 2 || strings.ReplaceAll(logged.String(), line, "") != "" {
		t.Fatalf("signalled %v, logged %q", signalled, logged.String())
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
