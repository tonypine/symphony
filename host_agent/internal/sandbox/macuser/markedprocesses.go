//go:build !windows

package macuser

import (
	"context"
	"errors"
	"fmt"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// endMarkedProcesses kills user's processes that carry mark ("NAME=value") in their environment and what
// those started, and checks they are gone: its error names each that still runs. Nothing is looked for by
// name, so what another session started is never touched.
func (d *Driver) endMarkedProcesses(user account, mark string) error {
	ctx, cancel := context.WithTimeout(context.Background(), controlTimeout)
	defer cancel()
	signal := d.Signal
	if signal == nil {
		signal = syscall.Kill
	}
	found := map[int]string{}
	deadline := time.Now().Add(killedWithin)
	for {
		running, err := d.markedProcesses(ctx, user, mark, found)
		if err != nil {
			return err
		}
		if len(running) == 0 {
			return nil
		}
		if !time.Now().Before(deadline) {
			still := make([]string, 0, len(running))
			for pid, command := range running {
				still = append(still, fmt.Sprintf("pid %d (%s)", pid, command))
			}
			sort.Strings(still)
			return fmt.Errorf("%s of %s still running %s after SIGKILL", strings.Join(still, ", "), user.name, killedWithin)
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

// markedProcesses are user's live processes that carry mark, those started by one, and those of found (by
// pid and program) that still run: a parent that ended no longer tells its child. Each is named by its
// program.
func (d *Driver) markedProcesses(ctx context.Context, user account, mark string, found map[int]string) (map[int]string, error) {
	// ps answers 1 when the user runs nothing. -E adds each command's environment after it.
	out, err := d.run(ctx, d.Tools.Ps, "-Eww", "-U", user.uid, "-o", "pid=,ppid=,stat=,command=")
	if err != nil && exitCode(err) != 1 {
		return nil, fmt.Errorf("listing the processes of %s: %w", user.name, err)
	}
	type process struct {
		pid, parent int
		program     string
	}
	var processes []process
	marked := map[int]string{}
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
	return marked, nil
}
