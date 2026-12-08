//go:build !windows

package desktop

import (
	"context"
	"os"
	osuser "os/user"
	"reflect"
	"sync"
	"syscall"
	"testing"
	"time"
)

func TestPsLinesBecomeProcessesWithPathsThatHoldSpaces(t *testing.T) {
	out := "  101 /System/Library/CoreServices/Finder.app/Contents/MacOS/Finder\n" +
		"  202 /tmp/qa/Symphony QA.app/Contents/MacOS/Symphony\n" +
		"not a line\n\n"
	want := []Process{
		{PID: 101, Path: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder"},
		{PID: 202, Path: "/tmp/qa/Symphony QA.app/Contents/MacOS/Symphony"},
	}
	if got := parseProcesses(out); !reflect.DeepEqual(got, want) {
		t.Fatalf("parsed %v, want %v", got, want)
	}
}

func TestTheLoginSessionsProcessesAreNotLeftovers(t *testing.T) {
	processes := []Process{
		{PID: 1, Path: "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"},
		{PID: 2, Path: "/usr/libexec/trustd"},
		{PID: 3, Path: "/Library/Apple/System/Library/CoreServices/XProtect.app/Contents/MacOS/XProtect"},
		{PID: 4, Path: "/Users/sym-1/build/Symphony.app/Contents/MacOS/Symphony"},
		{PID: 5, Path: "/opt/symphony/wda-mac/1.0/WebDriverAgentRunner-Runner.app/Contents/MacOS/WebDriverAgentRunner-Runner"},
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

func TestUserProcessesListsTheUsersOwnProcessesWithPs(t *testing.T) {
	user, err := osuser.Current()
	if err != nil {
		t.Skip(err)
	}
	processes, err := UserProcesses(user.Username)(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	for _, process := range processes {
		if process.PID == os.Getpid() {
			return
		}
	}
	t.Fatalf("the test's own process is not among %d listed", len(processes))
}
