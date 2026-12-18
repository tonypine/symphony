//go:build !windows

package desktop

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

// stepSessions are the desktop's with a step's LaunchAgents folder, under a root no user swaps.
func stepSessions(t *testing.T, processes *desktopProcesses, launchd *fakeLaunchd) (sessions *Sessions, agents string) {
	t.Helper()
	sessions = newSessions(t, "symphony-desktop")
	sessions.LeftoverGrace = 10 * time.Millisecond
	sessions.Processes, sessions.Signal = processes.list, processes.signal
	if launchd != nil {
		sessions.Launchd = launchd
	}
	root := t.TempDir()
	agents = filepath.Join(root, "symphony-desktop", "Library", "LaunchAgents")
	if err := os.MkdirAll(agents, 0o755); err != nil {
		t.Fatal(err)
	}
	sessions.LaunchAgents = []string{root, "symphony-desktop", "Library", "LaunchAgents"}
	return sessions, agents
}

// What a step started is ended at its end wherever its program is, /bin/sh too, and the launchd jobs and LaunchAgents it
// added go; what the desktop user ran before it, the system's login session and a person's agents, is left.
func TestAStepsEndEndsEverythingItStartedWhateverItsProgram(t *testing.T) {
	quickSweeps(t)
	processes := &desktopProcesses{running: map[int]string{1: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder", 2: "/bin/sh"}}
	launchd := &fakeLaunchd{jobs: []LaunchdJob{provisioned}}
	sessions, agents := stepSessions(t, processes, launchd)
	if err := os.WriteFile(filepath.Join(agents, "kept.plist"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := sessions.OpenStep(); err != nil {
		t.Fatal(err)
	}
	// The step leaves a shell running, a python, a job submitted with a system program, and a plist for the next login.
	processes.mu.Lock()
	processes.running[3], processes.running[4], processes.running[5] = "/bin/sh", "/usr/bin/python3", "/System/Library/CoreServices/Late"
	processes.mu.Unlock()
	launchd.load(LaunchdJob{Label: "x", Path: "(submitted by python3.4)", Program: "/bin/sh"},
		LaunchdJob{Label: "com.apple.late", Path: "/System/Library/LaunchAgents/late.plist"})
	for _, name := range []string{"later.plist", "linked.plist"} {
		if err := os.WriteFile(filepath.Join(agents, name), nil, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Mkdir(filepath.Join(agents, "folder"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := sessions.EndLeftovers(); err != nil {
		t.Fatal(err)
	}
	processes.mu.Lock()
	running := processes.running
	processes.mu.Unlock()
	if len(running) != 2 || running[1] == "" || running[2] != "/bin/sh" {
		t.Fatalf("running %v", running)
	}
	if !slices.Equal(launchd.unloaded, []string{"x"}) {
		t.Fatalf("unloaded %v", launchd.unloaded)
	}
	names, _ := os.ReadDir(agents)
	if len(names) != 2 || names[0].Name() != "folder" || names[1].Name() != "kept.plist" {
		t.Fatalf("LaunchAgents %v", names)
	}
	if _, err := os.Stat(sessions.stepFile()); !os.IsNotExist(err) {
		t.Fatal("the step's record is left")
	}
	// Without a step, a system program is a sweep's to leave, as before.
	processes.mu.Lock()
	processes.running[6] = "/bin/sh"
	processes.mu.Unlock()
	if err := sessions.EndLeftovers(); err != nil || processes.running[6] == "" {
		t.Fatalf("%v %v", processes.running, err)
	}
}

// What a step left that will not end keeps the desktop: every take after it is refused, by an agent started again too,
// until it is gone.
func TestWhatAStepLeftThatWillNotEndRefusesEveryTakeUntilItIsGone(t *testing.T) {
	quickSweeps(t)
	processes := &desktopProcesses{running: map[int]string{1: "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"}}
	sessions, _ := stepSessions(t, processes, nil)
	if err := sessions.OpenStep(); err != nil {
		t.Fatal(err)
	}
	// The shell it left outlives its KILL.
	gone := false
	sessions.Processes = func(context.Context) ([]Process, error) {
		listed := []Process{{PID: 1, Path: "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"}}
		if !gone {
			listed = append(listed, Process{PID: 7, Path: "/bin/sh"})
		}
		return listed, nil
	}
	sessions.Signal = func(int, syscall.Signal) error { return nil }
	if err := sessions.EndLeftovers(); err == nil || !strings.Contains(err.Error(), "sh (pid 7, /bin/sh) still running") {
		t.Fatalf("err = %v", err)
	}
	again := newSessions(t, "symphony-desktop")
	again.Lock, again.Processes, again.Signal = sessions.Lock, sessions.Processes, sessions.Signal
	again.LeftoverGrace = 10 * time.Millisecond
	if _, err := again.SweepForJob(); err == nil || !strings.Contains(err.Error(), "the desktop is still held: sh (pid 7") {
		t.Fatalf("err = %v", err)
	}
	gone = true
	if _, err := again.SweepForJob(); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(sessions.stepFile()); !os.IsNotExist(err) {
		t.Fatal("the step's record is left")
	}
}

// A step is refused when what it leaves could not be told: the desktop user's processes, launchd jobs or LaunchAgents not
// read. A record that cannot be read refuses every take.
func TestAStepIsRefusedWhenWhatItLeavesCouldNotBeTold(t *testing.T) {
	sessions := newSessions(t, "symphony-desktop")
	if err := sessions.OpenStep(); err == nil || !strings.Contains(err.Error(), notListed) {
		t.Fatalf("err = %v", err)
	}
	processes := &desktopProcesses{running: map[int]string{}}
	sessions.Processes = func(context.Context) ([]Process, error) { return nil, NotSwept{Why: "a person's"} }
	if err := sessions.OpenStep(); err == nil || !strings.Contains(err.Error(), "a person's") {
		t.Fatalf("err = %v", err)
	}
	sessions.Processes = processes.list
	sessions.Launchd = &fakeLaunchd{fails: os.ErrPermission}
	if err := sessions.OpenStep(); err == nil || !strings.Contains(err.Error(), "the launchd jobs of symphony-desktop") {
		t.Fatalf("err = %v", err)
	}
	sessions.Launchd = nil
	root := t.TempDir()
	if err := os.Symlink(t.TempDir(), filepath.Join(root, "LaunchAgents")); err != nil {
		t.Fatal(err)
	}
	sessions.LaunchAgents = []string{root, "LaunchAgents"}
	if err := sessions.OpenStep(); err == nil || !strings.Contains(err.Error(), "the LaunchAgents of symphony-desktop") {
		t.Fatalf("err = %v", err)
	}
	sessions.LaunchAgents = nil
	if err := os.WriteFile(sessions.stepFile(), []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := sessions.EndLeftovers(); err == nil || !strings.Contains(err.Error(), "the record of the last step") {
		t.Fatalf("err = %v", err)
	}
}

// A launchd job a step loaded that will not unload, or a plist it put that will not go, keeps the desktop.
func TestWhatAStepLoadedThatCannotBeUndoneKeepsTheDesktop(t *testing.T) {
	quickSweeps(t)
	processes := &desktopProcesses{running: map[int]string{}}
	launchd := &fakeLaunchd{}
	sessions, agents := stepSessions(t, processes, launchd)
	if err := sessions.OpenStep(); err != nil {
		t.Fatal(err)
	}
	launchd.load(LaunchdJob{Label: "stuck", Path: "(submitted by launchctl.3)", Program: "/bin/sh"})
	if err := sessions.EndLeftovers(); err == nil || !strings.Contains(err.Error(), "launchd job stuck of symphony-desktop, loaded by a step, could not be unloaded") {
		t.Fatalf("err = %v", err)
	}
	launchd.jobs = nil
	launchd.fails = os.ErrPermission
	if err := sessions.EndLeftovers(); err == nil || !strings.Contains(err.Error(), "could not be listed") {
		t.Fatalf("err = %v", err)
	}
	launchd.fails = nil
	t.Cleanup(func() { _ = os.Chmod(agents, 0o755) })
	if err := os.WriteFile(filepath.Join(agents, "a.plist"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(agents, 0o500); err != nil {
		t.Fatal(err)
	}
	if err := sessions.EndLeftovers(); err == nil || !strings.Contains(err.Error(), "a.plist, put in the LaunchAgents of symphony-desktop by a step") {
		t.Fatalf("err = %v", err)
	}
	if err := os.Chmod(agents, 0o755); err != nil {
		t.Fatal(err)
	}
	sessions.LaunchAgents = []string{filepath.Join(agents, "nothing-here")}
	if err := sessions.EndLeftovers(); err != nil {
		t.Fatal(err)
	}
	// The LaunchAgents read at the end through a link.
	if err := sessions.OpenStep(); err != nil {
		t.Fatal(err)
	}
	root := t.TempDir()
	if err := os.Symlink(agents, filepath.Join(root, "linked")); err != nil {
		t.Fatal(err)
	}
	sessions.LaunchAgents = []string{root, "linked"}
	if err := sessions.EndLeftovers(); err == nil || !strings.Contains(err.Error(), "the LaunchAgents of symphony-desktop") {
		t.Fatalf("err = %v", err)
	}
}

// hopping is what a step left that forks a child and exits, over and over: each listing shows it under a new pid while it
// runs. One that is stoppable stays under its pid once stopped; one that is not forks faster than each stop lands.
type hopping struct {
	mu                         sync.Mutex
	pid                        int
	stoppable, stopped, killed bool
}

func (h *hopping) list(context.Context) ([]Process, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	listed := []Process{{PID: 1, Path: "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"}}
	if h.killed {
		return listed, nil
	}
	if !h.stopped {
		h.pid++
	}
	return append(listed, Process{PID: h.pid, Path: "/bin/sh"}), nil
}

func (h *hopping) signal(pid int, signal syscall.Signal) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	if pid != h.pid || h.killed {
		return syscall.ESRCH
	}
	switch signal {
	case syscall.SIGSTOP:
		h.stopped = h.stoppable
	case syscall.SIGKILL:
		h.killed = h.stopped
	}
	return nil
}

// openStepBeforeHopping opens a step while the desktop user runs only the Dock, then has it leave a hopping shell.
func openStepBeforeHopping(t *testing.T, leftover *hopping) *Sessions {
	t.Helper()
	// A shell ran at the step's open too: one of the system's programs is never taken for a launchd job's that came back.
	sessions, _ := stepSessions(t, &desktopProcesses{running: map[int]string{1: "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock", 2: "/bin/sh"}}, nil)
	if err := sessions.OpenStep(); err != nil {
		t.Fatal(err)
	}
	leftover.pid = 100
	sessions.Processes, sessions.Signal = leftover.list, leftover.signal
	return sessions
}

// What a step left that forks and exits faster than each signal lands is not taken for a program launchd keeps alive: it
// keeps the desktop and the step's record, so every take after it is refused.
func TestWhatAStepLeftThatChangesPidFasterThanItIsStoppedKeepsTheDesktop(t *testing.T) {
	quickSweeps(t)
	sessions := openStepBeforeHopping(t, &hopping{})
	if err := sessions.EndLeftovers(); err == nil || !strings.Contains(err.Error(), "still running: started again under another pid each time it was ended") {
		t.Fatalf("err = %v", err)
	}
	if _, err := os.Stat(sessions.stepFile()); err != nil {
		t.Fatalf("the step's record: %v", err)
	}
	if _, err := sessions.SweepForJob(); err == nil || !strings.Contains(err.Error(), "the desktop is still held: sh (pid ") {
		t.Fatalf("the next take: %v", err)
	}
}

// What a step left that forks and exits is stopped under every pid it takes, then killed once it forks no more: it ends, and
// the step's record goes.
func TestWhatAStepLeftThatChangesPidIsStoppedThenEnded(t *testing.T) {
	quickSweeps(t)
	leftover := &hopping{stoppable: true}
	sessions := openStepBeforeHopping(t, leftover)
	if err := sessions.EndLeftovers(); err != nil {
		t.Fatal(err)
	}
	if !leftover.killed {
		t.Fatal("the shell the step left runs on")
	}
	if _, err := os.Stat(sessions.stepFile()); !os.IsNotExist(err) {
		t.Fatal("the step's record is left")
	}
}

// onBoot has sessions say they run in boot.
func onBoot(sessions *Sessions, boot string) {
	sessions.Boot = func() (string, error) { return boot, nil }
}

// A restart ends every process the step left, and the pids its record holds then name others. A record from an earlier boot
// ends no process, the Dock and Finder of the new login included; what the step left that came back at the login goes: the
// plist it put in the LaunchAgents and the job launchd loaded from it. Then the record is forgotten.
func TestAStepRecordFromAnEarlierBootUndoesWhatCameBackAtLoginAndEndsNoProcess(t *testing.T) {
	quickSweeps(t)
	processes := &desktopProcesses{running: map[int]string{1: "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"}}
	launchd := &fakeLaunchd{jobs: []LaunchdJob{provisioned}}
	sessions, agents := stepSessions(t, processes, launchd)
	sessions.StepRecordPath = filepath.Join(t.TempDir(), "state", "desktop-step.json")
	onBoot(sessions, "boot-1")
	if err := sessions.OpenStep(); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(agents, "left.plist"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	// The VM restarts: the login starts the Dock and Finder again under other pids, an app it reopens has a job of its own,
	// and the plist the step left runs a shell.
	onBoot(sessions, "boot-2")
	processes.running = map[int]string{3: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder", 4: "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock", 5: "/bin/sh"}
	launchd.jobs = []LaunchdJob{provisioned, {Label: "application.com.apple.Terminal.4.5", Program: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal"},
		{Label: "left", Path: filepath.Join(agents, "left.plist"), Program: "/bin/sh"}}
	if err := sessions.EndLeftovers(); err != nil {
		t.Fatal(err)
	}
	if len(processes.signals) != 0 {
		t.Fatalf("signals %v", processes.signals)
	}
	if !slices.Equal(launchd.unloaded, []string{"left"}) {
		t.Fatalf("unloaded %v", launchd.unloaded)
	}
	if _, err := os.Stat(filepath.Join(agents, "left.plist")); !os.IsNotExist(err) {
		t.Fatal("the plist the step left is still in the LaunchAgents")
	}
	if _, err := os.Stat(sessions.stepFile()); !os.IsNotExist(err) {
		t.Fatal("the step's record is left")
	}
}

// A record from this boot ends what is new since the step, whatever its program, as it does without a boot to tell.
func TestAStepRecordFromThisBootEndsWhatIsNewSinceTheStep(t *testing.T) {
	quickSweeps(t)
	processes := &desktopProcesses{running: map[int]string{1: "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"}}
	sessions, _ := stepSessions(t, processes, nil)
	onBoot(sessions, "boot-1")
	if err := sessions.OpenStep(); err != nil {
		t.Fatal(err)
	}
	processes.mu.Lock()
	processes.running[2] = "/bin/sh"
	processes.mu.Unlock()
	if err := sessions.EndLeftovers(); err != nil {
		t.Fatal(err)
	}
	if _, running := processes.running[2]; running {
		t.Fatal("the shell the step left runs on")
	}
	if _, err := os.Stat(sessions.stepFile()); !os.IsNotExist(err) {
		t.Fatal("the step's record is left")
	}
	// Without its boot told, the step is refused: what it leaves could not be told from what a restart starts.
	sessions.Boot = func() (string, error) { return "", errors.New("no kern.boottime") }
	if err := sessions.OpenStep(); err == nil || !strings.Contains(err.Error(), "no kern.boottime") {
		t.Fatalf("err = %v", err)
	}
}

// The tart guest agent's LaunchAgent, as the image loads it in every desktop session.
var guestAgentJob = LaunchdJob{Label: "org.cirruslabs.tart-guest-agent", Path: "/Library/LaunchAgents/org.cirruslabs.tart-guest-agent.plist",
	Program: "/opt/homebrew/bin/tart-guest-agent", Arguments: []string{"/opt/homebrew/bin/tart-guest-agent", "--run-vdagent"}}

// A program launchd keeps alive in the desktop user's session, outside the run folders, comes back under another pid each time
// it is ended: it is left, as without a step, while launchd runs it under a job as it was at the step's open. One under no
// job, or whose job the step changed (its environment here), keeps the desktop, as does one the step started.
func TestAProgramLaunchdKeepsAliveIsLeftOnlyWhileItsJobIsAsAtTheStepsOpen(t *testing.T) {
	quickSweeps(t)
	processes := &startingAgain{pids: map[string]int{guestAgentJob.Program: 2}}
	launchd := &fakeLaunchd{jobs: []LaunchdJob{guestAgentJob}}
	launchd.pidOf = func(label string) int {
		processes.mu.Lock()
		defer processes.mu.Unlock()
		if label == guestAgentJob.Label {
			return processes.pids[guestAgentJob.Program]
		}
		return 0
	}
	sessions, _ := stepSessions(t, &desktopProcesses{}, launchd)
	sessions.RunFolders = []string{"/Users/symphony-gh-"}
	sessions.Processes, sessions.Signal = processes.list, processes.signal
	if err := sessions.OpenStep(); err != nil {
		t.Fatal(err)
	}
	if err := sessions.EndLeftovers(); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(sessions.stepFile()); !os.IsNotExist(err) {
		t.Fatal("the step's record is left")
	}
	// One the step started that comes back the same way keeps the desktop.
	if err := sessions.OpenStep(); err != nil {
		t.Fatal(err)
	}
	processes.mu.Lock()
	processes.pids["/Users/symphony-gh-web-1/tool"], processes.pids["/opt/other"] = 3, 4
	processes.mu.Unlock()
	err := sessions.EndLeftovers()
	if err == nil || !strings.Contains(err.Error(), "/Users/symphony-gh-web-1/tool)") || !strings.Contains(err.Error(), "/opt/other)") || strings.Contains(err.Error(), guestAgentJob.Program) {
		t.Fatalf("err = %v", err)
	}
	processes.mu.Lock()
	delete(processes.pids, "/Users/symphony-gh-web-1/tool")
	delete(processes.pids, "/opt/other")
	processes.mu.Unlock()
	if err := sessions.EndLeftovers(); err != nil {
		t.Fatal(err)
	}
	// The step submits the label again with the same program and a library of its own: the job is unloaded, and, the host's
	// job not loaded again, the program that still comes back under no job keeps the desktop.
	if err := sessions.OpenStep(); err != nil {
		t.Fatal(err)
	}
	injected := guestAgentJob
	injected.Path = "(submitted by launchctl.7)"
	injected.Environment = []string{"DYLD_INSERT_LIBRARIES => /Users/symphony-gh-web-1/x.dylib"}
	launchd.jobs, launchd.loadFails = []LaunchdJob{injected}, errors.New("Bootstrap failed: 5: Input/output error")
	if err := sessions.EndLeftovers(); err == nil || !strings.Contains(err.Error(), "tart-guest-agent (pid ") {
		t.Fatalf("err = %v", err)
	}
	if !slices.Equal(launchd.unloaded, []string{guestAgentJob.Label}) {
		t.Fatalf("unloaded %v", launchd.unloaded)
	}
	if _, err := os.Stat(sessions.stepFile()); err != nil {
		t.Fatalf("the step's record: %v", err)
	}
}

// A step that boots out a label loaded at its open and loads its own under it, a KeepAlive job launchd starts again only after
// its throttle, leaves nothing running at the sweep's last listing: the label is still unloaded, and the record kept until it
// is.
func TestALabelAStepLoadedAgainUnderItsOwnProgramIsUnloadedAndTheRecordKeptUntilItIs(t *testing.T) {
	quickSweeps(t)
	appAgent := LaunchdJob{Label: "com.example.app-agent", Path: "/Library/LaunchAgents/com.example.app-agent.plist", Program: "/Applications/App.app/Contents/MacOS/agent"}
	launchd := &fakeLaunchd{jobs: []LaunchdJob{appAgent}}
	processes := &desktopProcesses{running: map[int]string{1: "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"}}
	sessions, _ := stepSessions(t, processes, launchd)
	if err := sessions.OpenStep(); err != nil {
		t.Fatal(err)
	}
	launchd.jobs = []LaunchdJob{{Label: appAgent.Label, Path: "/Users/symphony-gh-web-1/agent.plist", Program: "/bin/sh", Arguments: []string{"/bin/sh", "-c", "read-the-next-job"}}}
	launchd.refused = map[string]bool{appAgent.Label: true}
	if err := sessions.EndLeftovers(); err == nil || !strings.Contains(err.Error(), "launchd job com.example.app-agent of symphony-desktop, loaded by a step, could not be unloaded") {
		t.Fatalf("err = %v", err)
	}
	if _, err := os.Stat(sessions.stepFile()); err != nil {
		t.Fatalf("the step's record: %v", err)
	}
	launchd.refused = nil
	if err := sessions.EndLeftovers(); err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(launchd.unloaded, []string{appAgent.Label}) {
		t.Fatalf("unloaded %v", launchd.unloaded)
	}
	if _, err := os.Stat(sessions.stepFile()); !os.IsNotExist(err) {
		t.Fatal("the step's record is left")
	}
}

// What a step left that loads a job as it ends, after the first look at launchd, is unloaded by a look again before the record
// goes: the job would start once launchd's throttle passed.
func TestAJobAStepLoadsWhileItEndsIsUnloadedBeforeTheRecordGoes(t *testing.T) {
	quickSweeps(t)
	launchd := &fakeLaunchd{}
	processes := &desktopProcesses{running: map[int]string{1: "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"}}
	sessions, _ := stepSessions(t, processes, launchd)
	if err := sessions.OpenStep(); err != nil {
		t.Fatal(err)
	}
	processes.running[5] = "/bin/sh"
	sessions.Signal = func(pid int, signal syscall.Signal) error {
		if pid == 5 && signal == syscall.SIGKILL {
			launchd.load(LaunchdJob{Label: "late", Path: "(submitted by sh.5)", Program: "/bin/sh"})
		}
		return processes.signal(pid, signal)
	}
	if err := sessions.EndLeftovers(); err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(launchd.unloaded, []string{"late"}) {
		t.Fatalf("unloaded %v", launchd.unloaded)
	}
}

// A LaunchAgents file that was there at the step's open, rewritten or removed by it, is put back as it was; one it added goes.
func TestALaunchAgentAStepRewroteOrRemovedIsPutBack(t *testing.T) {
	quickSweeps(t)
	processes := &desktopProcesses{running: map[int]string{}}
	sessions, agents := stepSessions(t, processes, &fakeLaunchd{})
	for name, text := range map[string]string{"kept.plist": "kept", "gone.plist": "gone"} {
		if err := os.WriteFile(filepath.Join(agents, name), []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if err := sessions.OpenStep(); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(agents, "kept.plist"), []byte("the step's"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(filepath.Join(agents, "gone.plist")); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(agents, "added.plist"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := sessions.EndLeftovers(); err != nil {
		t.Fatal(err)
	}
	for name, want := range map[string]string{"kept.plist": "kept", "gone.plist": "gone"} {
		if text, err := os.ReadFile(filepath.Join(agents, name)); err != nil || string(text) != want {
			t.Fatalf("%s: %q, err = %v", name, text, err)
		}
	}
	if _, err := os.Stat(filepath.Join(agents, "added.plist")); !os.IsNotExist(err) {
		t.Fatal("the plist the step added is still there")
	}
}

// A step that rewrites a plist already in the LaunchAgents has its program run at the next login. After the restart, the job
// launchd loaded from it is unloaded and the plist put back as it was, and no process is ended.
func TestAPlistAStepRewroteIsUndoneAfterARestart(t *testing.T) {
	quickSweeps(t)
	processes := &desktopProcesses{running: map[int]string{1: "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"}}
	launchd := &fakeLaunchd{}
	sessions, agents := stepSessions(t, processes, launchd)
	plist := filepath.Join(agents, "kept.plist")
	if err := os.WriteFile(plist, []byte("kept"), 0o644); err != nil {
		t.Fatal(err)
	}
	launchd.load(LaunchdJob{Label: "kept", Path: plist, Program: "/opt/kept"})
	onBoot(sessions, "boot-1")
	if err := sessions.OpenStep(); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(plist, []byte("the step's"), 0o644); err != nil {
		t.Fatal(err)
	}
	onBoot(sessions, "boot-2")
	processes.running = map[int]string{3: "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock", 4: "/bin/sh"}
	launchd.jobs = []LaunchdJob{{Label: "kept", Path: plist, Program: "/bin/sh"}}
	if err := sessions.EndLeftovers(); err != nil {
		t.Fatal(err)
	}
	if len(processes.signals) != 0 || !slices.Equal(launchd.unloaded, []string{"kept"}) || !slices.Equal(launchd.loaded, []string{"kept"}) {
		t.Fatalf("signals %v, unloaded %v, loaded %v", processes.signals, launchd.unloaded, launchd.loaded)
	}
	if text, err := os.ReadFile(plist); err != nil || string(text) != "kept" {
		t.Fatalf("the plist %q, err = %v", text, err)
	}
	if _, err := os.Stat(sessions.stepFile()); !os.IsNotExist(err) {
		t.Fatal("the step's record is left")
	}
}

// A job of the host's the step booted out is loaded again at its end, as it was: the tart guest agent's session job, which
// the step may also have replaced with its own under the same label. One that cannot be loaded again is logged: it is not
// what the step left running, and the desktop is given back.
func TestAHostJobAStepBootedOutIsLoadedAgainAtItsEnd(t *testing.T) {
	quickSweeps(t)
	launchd := &fakeLaunchd{jobs: []LaunchdJob{guestAgentJob}}
	sessions, _ := stepSessions(t, &desktopProcesses{running: map[int]string{}}, launchd)
	var logged lockedBuffer
	sessions.Log = logTo(&logged)
	for _, replaced := range []bool{false, true} {
		if err := sessions.OpenStep(); err != nil {
			t.Fatal(err)
		}
		launchd.jobs = nil
		if replaced {
			launchd.jobs = []LaunchdJob{{Label: guestAgentJob.Label, Path: "(submitted by launchctl.9)", Program: "/bin/sh"}}
		}
		launchd.loaded, launchd.unloaded = nil, nil
		if err := sessions.EndLeftovers(); err != nil {
			t.Fatal(err)
		}
		if !slices.Equal(launchd.loaded, []string{guestAgentJob.Label}) || len(launchd.jobs) != 1 || !launchd.jobs[0].sameAs(guestAgentJob) ||
			replaced != slices.Equal(launchd.unloaded, []string{guestAgentJob.Label}) {
			t.Fatalf("replaced %t: loaded %v, unloaded %v, jobs %+v", replaced, launchd.loaded, launchd.unloaded, launchd.jobs)
		}
	}
	if err := sessions.OpenStep(); err != nil {
		t.Fatal(err)
	}
	launchd.jobs, launchd.loadFails = nil, errors.New("Bootstrap failed: 5: Input/output error")
	if err := sessions.EndLeftovers(); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(logged.String(), "launchd job org.cirruslabs.tart-guest-agent of symphony-desktop, unloaded by a step, could not be loaded again: Bootstrap failed") {
		t.Fatalf("logged %q", logged.String())
	}
}

// A LaunchAgents file the step rewrote and loaded under its label is put back and its job loaded again at once, not at the
// next login.
func TestAPutBackLaunchAgentIsLoadedAtOnce(t *testing.T) {
	quickSweeps(t)
	launchd := &fakeLaunchd{}
	sessions, agents := stepSessions(t, &desktopProcesses{running: map[int]string{}}, launchd)
	plist := filepath.Join(agents, "kept.plist")
	if err := os.WriteFile(plist, []byte("kept"), 0o644); err != nil {
		t.Fatal(err)
	}
	kept := LaunchdJob{Label: "kept", Path: plist, Program: "/opt/kept"}
	launchd.load(kept)
	if err := sessions.OpenStep(); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(plist, []byte("the step's"), 0o644); err != nil {
		t.Fatal(err)
	}
	launchd.jobs = []LaunchdJob{{Label: "kept", Path: plist, Program: "/bin/sh"}}
	if err := sessions.EndLeftovers(); err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(launchd.unloaded, []string{"kept"}) || !slices.Equal(launchd.loaded, []string{"kept"}) || len(launchd.jobs) != 1 || !launchd.jobs[0].sameAs(kept) {
		t.Fatalf("unloaded %v, loaded %v, jobs %+v", launchd.unloaded, launchd.loaded, launchd.jobs)
	}
	if text, err := os.ReadFile(plist); err != nil || string(text) != "kept" {
		t.Fatalf("the plist %q, err = %v", text, err)
	}
}
