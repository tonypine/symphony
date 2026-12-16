//go:build !windows

package macuser

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"slices"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/desktop"
	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

// endMarkedProcesses kills user's processes that carry mark ("NAME=value") in their environment and what
// those started, and checks they are gone: its error names each that still runs. Nothing is looked for by
// name, so what another session started is never touched. A process whose environment macOS hides (a system
// or restricted program's) and that nothing tells is another's may be this session's: then the end is not
// checked (uisession.NotChecked), and the process named. known are the hidden ones that ran when the session
// started.
func (d *Driver) endMarkedProcesses(user account, mark string, known map[int]string) error {
	ctx, cancel := context.WithTimeout(context.Background(), controlTimeout)
	defer cancel()
	signal := d.Signal
	if signal == nil {
		signal = syscall.Kill
	}
	found := map[int]string{}
	deadline := time.Now().Add(killedWithin)
	for {
		running, hidden, err := d.markedProcesses(ctx, user, mark, found)
		if err != nil {
			return uisession.NotChecked{Why: err.Error()}
		}
		if len(running) == 0 {
			for pid, program := range hidden {
				if known[pid] == program || d.systemService(pid, program) {
					delete(hidden, pid)
				}
			}
			if len(hidden) == 0 {
				return nil
			}
			return uisession.NotChecked{Why: fmt.Sprintf("macOS hides the environment of %s of %s, so whether the pass started it is not known", strings.Join(namedProcesses(hidden), ", "), user.name)}
		}
		if !time.Now().Before(deadline) {
			return uisession.StillRunning{
				Programs: slices.Collect(maps.Values(running)),
				Detail:   fmt.Sprintf("%s of %s still running %s after SIGKILL", strings.Join(namedProcesses(running), ", "), user.name, killedWithin),
			}
		}
		for pid, command := range running {
			found[pid] = command
			if err := signal(pid, syscall.SIGKILL); err != nil && !errors.Is(err, syscall.ESRCH) {
				return fmt.Errorf("ending pid %d (%s) of %s: %w", pid, command, user.name, err)
			}
		}
		time.Sleep(100 * time.Millisecond)
	}
}

func namedProcesses(processes map[int]string) []string {
	named := make([]string, 0, len(processes))
	for pid, program := range processes {
		named = append(named, fmt.Sprintf("pid %d (%s)", pid, program))
	}
	sort.Strings(named)
	return named
}

// serviceFolders hold the programs macOS itself runs for a user, on demand, with no environment to read:
// none is an adapter's to start. An app of the system (/System/Applications) is.
var serviceFolders = []string{"/System/Library/", "/System/iOSSupport/", "/usr/libexec/", "/usr/sbin/"}

// systemService: the program pid runs, as the kernel holds it, is one of macOS's own services.
func (d *Driver) systemService(pid int, program string) bool {
	if path, err := desktop.ExecutablePath(pid); err == nil {
		program = path
	}
	return slices.ContainsFunc(serviceFolders, func(folder string) bool { return strings.HasPrefix(program, folder) })
}

// hiddenProcesses are user's processes whose environment macOS hides, as they run now: what a session that
// starts next did not start.
func (d *Driver) hiddenProcesses(user account) map[int]string {
	ctx, cancel := context.WithTimeout(context.Background(), controlTimeout)
	defer cancel()
	_, hidden, err := d.markedProcesses(ctx, user, "", nil)
	if err != nil {
		// Then none is known: one that stays is said not to be checked.
		d.Log.Printf("ui session: %v", err)
	}
	return hidden
}

// markedProcesses are user's live processes that carry mark, those started by one, and those of found (by
// pid and program) that still run: a parent that ended no longer tells its child. Each is named by its
// program. hidden are those whose environment ps does not show and whose parents do not tell whose they are
// either: none of them, up to launchd, is a process that shows its own.
func (d *Driver) markedProcesses(ctx context.Context, user account, mark string, found map[int]string) (marked, hidden map[int]string, err error) {
	// ps answers 1 when the user runs nothing. -E adds each command's environment after it.
	out, err := d.run(ctx, d.Tools.Ps, "-Eww", "-U", user.uid, "-o", "pid=,ppid=,stat=,command=")
	if err != nil && !saysNothingRuns(err) {
		return nil, nil, fmt.Errorf("listing the processes of %s: %w", user.name, err)
	}
	// The same without the environments: a process that reads the same in both has its own hidden.
	plain, err := d.run(ctx, d.Tools.Ps, "-ww", "-U", user.uid, "-o", "pid=,ppid=,stat=,command=")
	if err != nil && !saysNothingRuns(err) {
		return nil, nil, fmt.Errorf("listing the processes of %s: %w", user.name, err)
	}
	commands := map[string]string{}
	for _, line := range strings.Split(string(plain), "\n") {
		if fields := strings.Fields(line); len(fields) >= 4 {
			commands[fields[0]] = strings.Join(fields[3:], " ")
		}
	}
	type process struct {
		pid, parent  int
		program      string
		shown, ended bool
	}
	var processes []process
	marked, hidden = map[int]string{}, map[int]string{}
	for _, line := range strings.Split(string(out), "\n") {
		fields := strings.Fields(line)
		if len(fields) < 4 || strings.HasPrefix(fields[2], "Z") {
			continue
		}
		pid, pidErr := strconv.Atoi(fields[0])
		parent, parentErr := strconv.Atoi(fields[1])
		if pidErr != nil || parentErr != nil {
			continue
		}
		one := process{pid: pid, parent: parent, program: fields[3]}
		command, still := commands[fields[0]]
		one.ended = !still
		one.shown = strings.HasPrefix(strings.Join(fields[3:], " "), command+" ")
		processes = append(processes, one)
		for _, field := range fields[4:] {
			if field == mark {
				marked[pid] = one.program
			}
		}
		if found[pid] == one.program {
			marked[pid] = one.program
		}
	}
	for more := true; more; {
		more = false
		for _, one := range processes {
			_, known := marked[one.pid]
			if _, child := marked[one.parent]; child && !known {
				marked[one.pid], more = one.program, true
			}
		}
	}
	byPID := map[int]process{}
	for _, one := range processes {
		byPID[one.pid] = one
	}
	for _, one := range processes {
		orphan := !one.shown && !one.ended
		for above, seen := byPID[one.parent], 0; orphan && above.pid != 0 && seen < len(processes); above, seen = byPID[above.parent], seen+1 {
			orphan = !above.shown
		}
		if _, ours := marked[one.pid]; orphan && !ours {
			hidden[one.pid] = one.program
		}
	}
	return marked, hidden, nil
}
