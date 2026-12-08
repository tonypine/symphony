//go:build !windows

package desktop

import (
	"context"
	"os"
	"os/exec"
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
// system's agents), which a pass never starts and never ends.
var systemFolders = []string{"/System/", "/usr/", "/bin/", "/sbin/", "/Library/Apple/"}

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
	for _, folder := range systemFolders {
		if strings.HasPrefix(path, folder) {
			return true
		}
	}
	return false
}

// sweep ends the desktop user's leftover processes: TERM, then KILL for those still there after
// the grace. It runs when a pass takes the desktop and when it gives it back, so no app of one pass
// (or of a desktop job before it) lives on into the next ticket's home. Without Processes it does
// nothing; a listing that fails leaves the processes as they are.
func (s *Sessions) sweep() {
	if s.Processes == nil {
		return
	}
	signal := s.Signal
	if signal == nil {
		signal = syscall.Kill
	}
	grace := s.LeftoverGrace
	if grace == 0 {
		grace = leftoverStopGrace
	}
	ctx, cancel := context.WithTimeout(context.Background(), grace+5*time.Second)
	defer cancel()
	list := func() []Process {
		processes, err := s.Processes(ctx)
		if err != nil {
			return nil
		}
		return leftovers(processes)
	}
	left := list()
	for _, process := range left {
		_ = signal(process.PID, syscall.SIGTERM)
	}
	deadline := time.Now().Add(grace)
	for len(left) > 0 && time.Now().Before(deadline) {
		time.Sleep(leftoverPoll)
		left = list()
	}
	for _, process := range left {
		_ = signal(process.PID, syscall.SIGKILL)
	}
}
