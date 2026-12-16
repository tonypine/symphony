//go:build !windows

package desktop

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// Process is one process of the desktop user: its pid and the path of its executable.
type Process struct {
	PID  int
	Path string
}

// systemFolders hold the executables of the desktop user's login session (Finder, the Dock, the
// system's agents), which a pass never starts and never ends. /usr/local/ is not one: a user can
// write there (Homebrew), so a binary there, a Homebrew daemon of the desktop user included, is
// swept like any other.
var systemFolders = []string{"/System/", "/usr/", "/bin/", "/sbin/", "/Library/Apple/"}

const userFolderUnderSystem = "/usr/local/"

// leftoverStopGrace is how long a leftover process has between TERM and KILL, unless
// Sessions.LeftoverGrace says otherwise.
const leftoverStopGrace = 2 * time.Second

// leftoverPoll is how often the leftovers are listed again while they end.
var leftoverPoll = 100 * time.Millisecond

// UserProcesses lists user's processes, the agent's own left out: each one's pid and the path of
// its executable as the kernel holds it. argv[0] is the process's to choose (a relative name, or a
// system path it is not), so it never names the executable.
func UserProcesses(user string) func(ctx context.Context) ([]Process, error) {
	return func(ctx context.Context) ([]Process, error) {
		out, err := exec.CommandContext(ctx, "ps", "-U", user, "-o", "pid=").Output()
		if err != nil {
			return nil, err
		}
		return processesOf(parsePIDs(string(out)), os.Getpid(), execPath), nil
	}
}

// parsePIDs reads ps's one pid per line.
func parsePIDs(out string) []int {
	var pids []int
	for _, line := range strings.Split(out, "\n") {
		if pid, err := strconv.Atoi(strings.TrimSpace(line)); err == nil {
			pids = append(pids, pid)
		}
	}
	return pids
}

// processesOf resolves each pid's executable path, leaving out own and the pids whose path cannot
// be read (a process that ended since the listing).
func processesOf(pids []int, own int, pathOf func(pid int) (string, error)) []Process {
	var processes []Process
	for _, pid := range pids {
		if pid == own {
			continue
		}
		path, err := pathOf(pid)
		if err != nil || path == "" {
			continue
		}
		processes = append(processes, Process{PID: pid, Path: path})
	}
	return processes
}

// resolvedExecPath is the kernel's exec path as the sweep judges it: an absolute path with its
// symlinks resolved, or only cleaned when they cannot be (a binary deleted since its exec), so a
// path such as /System/../tmp/x names /tmp/x. A relative path, resolved against no known folder,
// is refused and its process left alone.
func resolvedExecPath(path string, resolve func(string) (string, error)) (string, error) {
	if !filepath.IsAbs(path) {
		return "", fmt.Errorf("exec path %q is not absolute", path)
	}
	if resolved, err := resolve(path); err == nil {
		return resolved, nil
	}
	return filepath.Clean(path), nil
}

// leftovers are the processes outside the login session: every one whose executable is not the
// system's. An app the adapter started through Launch Services is not in the adapter's process
// group, so the group's kill misses it; it is one of these.
func leftovers(processes []Process) []Process {
	var found []Process
	for _, process := range processes {
		if !systemExecutable(process.Path) {
			found = append(found, process)
		}
	}
	return found
}

func systemExecutable(path string) bool {
	if strings.HasPrefix(path, userFolderUnderSystem) {
		return false
	}
	for _, folder := range systemFolders {
		if strings.HasPrefix(path, folder) {
			return true
		}
	}
	return false
}

// sweep ends the desktop user's leftover processes and checks that they are gone: TERM, then KILL for
// those still there after the grace. It runs when a pass takes the desktop and before it gives it
// back, so no app of one pass (or of a desktop job before it) lives on into the next ticket's home.
// Its error names each process still running after its KILL, or why the processes could not be
// listed. A process that starts again under another pid (launchd keeps it alive) is killed once
// more, then left and logged: it is not the one the pass left. Without Processes it does nothing.
func (s *Sessions) sweep() error {
	if s.Processes == nil {
		return nil
	}
	signal := s.Signal
	if signal == nil {
		signal = syscall.Kill
	}
	grace := s.LeftoverGrace
	if grace == 0 {
		grace = leftoverStopGrace
	}
	ctx, cancel := context.WithTimeout(context.Background(), grace+2*killedWithin+5*time.Second)
	defer cancel()
	list := func() ([]Process, error) {
		processes, err := s.Processes(ctx)
		if err != nil {
			return nil, fmt.Errorf("the processes of %s could not be listed: %w", s.User, err)
		}
		return leftovers(processes), nil
	}
	left, err := list()
	if err != nil {
		return err
	}
	for _, process := range left {
		// A refused TERM is the KILL's to repeat, and its error is then said.
		_ = signal(process.PID, syscall.SIGTERM)
	}
	deadline := time.Now().Add(grace)
	for len(left) > 0 && time.Now().Before(deadline) {
		time.Sleep(leftoverPoll)
		if left, err = list(); err != nil {
			return err
		}
	}
	for range 2 {
		if len(left) == 0 {
			return nil
		}
		if left, err = killAndCheck(left, signal, list); err != nil {
			return err
		}
	}
	if len(left) > 0 && s.Log != nil {
		s.Log.Printf("desktop: processes of %s that start again each time they are ended are left: %s", s.User, describe(left))
	}
	return nil
}

// killedWithin is how long a process has to be gone once it was sent KILL.
var killedWithin = 5 * time.Second

// killAndCheck sends each process KILL and waits until none of them runs: its error names those that
// still do. It answers the leftovers listed last, which are others than these.
func killAndCheck(processes []Process, signal func(int, syscall.Signal) error, list func() ([]Process, error)) ([]Process, error) {
	refused := map[Process]error{}
	for _, process := range processes {
		if err := signal(process.PID, syscall.SIGKILL); err != nil && !errors.Is(err, syscall.ESRCH) {
			refused[process] = err
		}
	}
	deadline := time.Now().Add(killedWithin)
	for {
		left, err := list()
		if err != nil {
			return nil, err
		}
		var still []Process
		for _, process := range processes {
			if slices.Contains(left, process) {
				still = append(still, process)
			}
		}
		if len(still) == 0 {
			return left, nil
		}
		if !time.Now().Before(deadline) {
			text := describe(still) + fmt.Sprintf(" still running %s after SIGKILL", killedWithin)
			for _, process := range still {
				if err := refused[process]; err != nil {
					text += fmt.Sprintf("; the signal to pid %d failed: %v", process.PID, err)
				}
			}
			return nil, errors.New(text)
		}
		time.Sleep(leftoverPoll)
	}
}

// describe names processes: "Symphony (pid 12, /path/Symphony), ...".
func describe(processes []Process) string {
	named := make([]string, len(processes))
	for i, process := range processes {
		named[i] = fmt.Sprintf("%s (pid %d, %s)", filepath.Base(process.Path), process.PID, process.Path)
	}
	return strings.Join(named, ", ")
}
