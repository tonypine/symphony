package docker

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

const (
	// memoryCurrent is what the sandbox holds of the host's memory, in bytes, and memoryStat what it is made of
	// (cgroup v2).
	memoryCurrent = "/sys/fs/cgroup/memory.current"
	memoryStat    = "/sys/fs/cgroup/memory.stat"
	// memoryMarginMB is what a run's app services keep to grow in over what they use.
	memoryMarginMB = 512
	// runsSlice is the control group every sandbox of a host that shares its memory is in, with its app services: the
	// system's own limit on them together (HoldTogether).
	runsSlice = "symphonyruns.slice"
	// runsOOMScore has the system end a process of a run, should the whole host run out of memory: never one of a
	// deployed site, of a GitHub job or of the agent, whose scores are lower.
	runsOOMScore = 500
)

// memoryUsedMB is what container (a ticket's sandbox, or an app service of it) uses of the host's memory, in MB, false when it can't be read. The files
// it read and has not touched since (inactive_file) are not counted: the system drops them when memory is asked for.
func memoryUsedMB(ctx context.Context, container string) (int, bool) {
	ctx, cancel := context.WithTimeout(ctx, controlTimeout)
	defer cancel()
	output, err := run(ctx, nil, nil, "exec", container, "cat", memoryCurrent, memoryStat)
	if err != nil {
		return 0, false
	}
	current, stat, _ := strings.Cut(string(output), "\n")
	used, err := strconv.Atoi(strings.TrimSpace(current))
	if err != nil {
		return 0, false
	}
	for _, line := range strings.Split(stat, "\n") {
		if bytes, found := strings.CutPrefix(line, "inactive_file "); found {
			if droppable, err := strconv.Atoi(strings.TrimSpace(bytes)); err == nil {
				used = max(used-droppable, 0)
			}
		}
	}
	return (used + 1<<20 - 1) >> 20, true
}

// GiveMemory is sandbox.SharedMemory.
func (d *Driver) GiveMemory(ctx context.Context, box sandbox.Sandbox, memory sandbox.RunMemory) error {
	d.agentMu.Lock()
	limits, held := d.limits[box.Key]
	if held {
		limits.MemoryMB, limits.MemoryReservationMB, limits.GoingRuns = memory.MostMB, memory.GuaranteedMB, memory.GoingRuns
		d.limits[box.Key] = limits
	}
	d.agentMu.Unlock()
	if !held {
		return fmt.Errorf("sandbox %s is not one this agent set up", box.Key)
	}
	services, _ := d.heldServices(box.Key)
	return services.resize(ctx)
}

// HasOwnMemory is sandbox.SharedMemory: Docker puts a container in runsSlice only as it makes it, and one made again would
// lose the sandbox user's home, the agent's session included.
func (d *Driver) HasOwnMemory(ctx context.Context, box sandbox.Sandbox, arriving *sandbox.Spec) (bool, error) {
	container, err := d.inspect(ctx, box.Key)
	if err != nil || container == nil || container.HostConfig.CgroupParent == runsSlice {
		return false, err
	}
	if arriving == nil || !container.outdated(arriving.Image) {
		return true, nil
	}
	state, err := d.Health(ctx, box)
	return state == sandbox.StateRunning, err
}

// HoldTogether is sandbox.SharedMemory: the limits of runsSlice, which systemd keeps until the host restarts. The system
// slows the runs down from the brake on, and keeps what is guaranteed to them from the rest of the host. The slice is
// started first, so its control group, whose events are watched, stays while no run goes on.
func (d *Driver) HoldTogether(ctx context.Context, memory sandbox.RunsMemory) error {
	brake := "infinity"
	if brakeMB := memory.BrakeMB(); brakeMB > 0 {
		brake = strconv.Itoa(brakeMB) + "M"
	}
	if _, err := runProgram(ctx, d.Systemctl, nil, nil, "start", runsSlice); err != nil {
		return err
	}
	_, err := runProgram(ctx, d.Systemctl, nil, nil, "set-property", "--runtime", runsSlice,
		"MemoryMax="+strconv.Itoa(memory.RoomMB)+"M", "MemoryHigh="+brake, "MemoryLow="+strconv.Itoa(memory.GuaranteedMB*memory.GoingRuns)+"M", "MemorySwapMax=0")
	if err != nil || memory.BrakeMB() == 0 {
		return err
	}
	if err := d.watchMemoryEvents(); err != nil {
		return fmt.Errorf("the system can't say when it slows them down, so none is chosen before it ends one: %w", err)
	}
	return nil
}

// SlowedDown is sandbox.SharedMemory.
func (d *Driver) SlowedDown() <-chan struct{} { return d.slowedDown() }

func (d *Driver) slowedDown() chan struct{} {
	d.slowedOnce.Do(func() { d.slowed = make(chan struct{}, 1) })
	return d.slowed
}

// watchMemoryEvents has the system tell each change of runsSlice's memory.events, whose count goes up as it slows the runs
// down. Asked again of the same file it changes nothing; of one made anew, it watches that one.
func (d *Driver) watchMemoryEvents() error {
	d.memoryEventsMu.Lock()
	defer d.memoryEventsMu.Unlock()
	if d.memoryEvents == nil {
		events, err := openFileEvents()
		if err != nil {
			return err
		}
		d.memoryEvents = events
		go d.tellSlowedDown(events)
	}
	return watchFile(d.memoryEvents, filepath.Join(d.ControlGroups, runsSlice, "memory.events"))
}

// tellSlowedDown tells SlowedDown each notice of events, until they can't be read: the next HoldTogether opens them again.
func (d *Driver) tellSlowedDown(events *os.File) {
	notice := make([]byte, 4096)
	for {
		if _, err := events.Read(notice); err != nil {
			d.memoryEventsMu.Lock()
			d.memoryEvents = nil
			d.memoryEventsMu.Unlock()
			return
		}
		select {
		case d.slowedDown() <- struct{}{}:
		default:
		}
	}
}

// groupArgs put a container in runsSlice when the host's runs share its memory.
func groupArgs(limits sandbox.Limits) []string {
	if limits.MemoryReservationMB <= 0 {
		return nil
	}
	return []string{"--cgroup-parent", runsSlice, "--oom-score-adj", strconv.Itoa(runsOOMScore)}
}

// controlGroup is the folder of container id's control group in runsSlice.
func (d *Driver) controlGroup(id string) string {
	return filepath.Join(d.ControlGroups, runsSlice, "docker-"+id+".scope")
}

// readUsedMB is what the control group in folder uses, in MB, less the files and the caches the system drops when memory
// is asked for.
func readUsedMB(folder string) (int, bool) {
	current, err := os.ReadFile(filepath.Join(folder, "memory.current"))
	if err != nil {
		return 0, false
	}
	used, err := strconv.Atoi(strings.TrimSpace(string(current)))
	if err != nil {
		return 0, false
	}
	stat, err := os.ReadFile(filepath.Join(folder, "memory.stat"))
	if err != nil {
		return 0, false
	}
	for _, line := range strings.Split(string(stat), "\n") {
		name, value, _ := strings.Cut(line, " ")
		if name == "inactive_file" || name == "active_file" || name == "slab_reclaimable" {
			droppable, _ := strconv.Atoi(value)
			used -= droppable
		}
	}
	return max(used, 0) >> 20, true
}

// UsedTogetherMB is sandbox.SharedMemory.
func (d *Driver) UsedTogetherMB() (int, bool) {
	return readUsedMB(filepath.Join(d.ControlGroups, runsSlice))
}

// UsedByRunMB is sandbox.SharedMemory.
func (d *Driver) UsedByRunMB(ctx context.Context) (map[string]int, error) {
	ctx, cancel := context.WithTimeout(ctx, controlTimeout)
	defer cancel()
	output, err := run(ctx, nil, nil, "ps", "--no-trunc", "--filter", "label=symphony.ticket", "--format", `{{.Label "symphony.ticket"}} {{.ID}}`)
	if err != nil {
		return nil, err
	}
	used := map[string]int{}
	for _, line := range strings.Split(strings.TrimSpace(string(output)), "\n") {
		if ticket, id, found := strings.Cut(line, " "); found {
			containerMB, _ := readUsedMB(d.controlGroup(id))
			used[ticket] += containerMB
		}
	}
	return used, nil
}

// StopForMemory is sandbox.SharedMemory. The system itself ends the sandbox: its limit goes down to what is guaranteed to
// the run, less what its services use, and it ends whole (memory.oom.group). One that gave the memory back meanwhile goes
// on. The services of one that ended go too.
func (d *Driver) StopForMemory(ctx context.Context, box sandbox.Sandbox, usedMB int) (bool, error) {
	services, held := d.heldServices(box.Key)
	if !held {
		return false, fmt.Errorf("sandbox %s is not one this agent set up", box.Key)
	}
	d.agentMu.Lock()
	folder := d.controlGroup(d.containerIDs[box.Key])
	guaranteedMB := services.limits.MemoryReservationMB
	set(&d.memoryStops, box.Key, sandbox.MemoryStop{UsedMB: usedMB, GuaranteedMB: guaranteedMB})
	d.agentMu.Unlock()
	forgetStop := func() {
		d.agentMu.Lock()
		delete(d.memoryStops, box.Key)
		d.agentMu.Unlock()
	}
	sandboxMB, _ := readUsedMB(folder)
	keptMB := max(guaranteedMB-max(usedMB-sandboxMB, 0), 1)
	if err := setStopsWhole(folder, true); err != nil {
		forgetStop()
		return false, err
	}
	limit := filepath.Join(folder, "memory.max")
	if _, err := os.Stat(limit); err != nil {
		forgetStop()
		return false, err
	}
	lowerLimit := func() error { return writeWaiting(limit, strconv.Itoa(keptMB<<20)) }
	if err := lowerLimit(); err != nil {
		forgetStop()
		return false, err
	}
	for ended := time.Now().Add(d.StopWait); time.Now().Before(ended); time.Sleep(100 * time.Millisecond) {
		container, err := d.inspect(ctx, box.Key)
		if err == nil && (container == nil || container.State.Status != "running") {
			return true, services.removeServices(ctx)
		}
		// A signal to the agent cuts the system's work short: it is asked again. The group of one that just ended is gone.
		_ = lowerLimit()
	}
	forgetStop()
	return false, services.resize(ctx)
}

// setStopsWhole has the system end every process of the control group in folder at once when it ends one for memory, or
// only that one. Docker sets it back to one at each update of a container's limits. A sandbox made before the group is not
// in it until it is next made (HasOwnMemory): nothing to set.
func setStopsWhole(folder string, whole bool) error {
	value := "0"
	if whole {
		value = "1"
	}
	file, err := os.OpenFile(filepath.Join(folder, "memory.oom.group"), os.O_WRONLY|os.O_TRUNC, 0)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	_, err = file.WriteString(value)
	return errors.Join(err, file.Close())
}

// serveMemory answers uisession.MemoryPath for the ticket's sandbox: how many runs share the host's memory with it, itself
// included, and what of it is guaranteed to it, both zero on a host that shares none and for a sandbox with memory of its
// own.
func (d *Driver) serveMemory(ticket string) http.Handler {
	return http.HandlerFunc(func(writer http.ResponseWriter, _ *http.Request) {
		d.agentMu.Lock()
		limits := d.limits[ticket]
		if d.ownMemory[ticket] {
			limits = sandbox.Limits{}
		}
		d.agentMu.Unlock()
		writer.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(writer).Encode(map[string]int{"going_runs": limits.GoingRuns, "guaranteed_mb": limits.MemoryReservationMB})
	})
}

func set[Value any](values *map[string]Value, key string, value Value) {
	if *values == nil {
		*values = map[string]Value{}
	}
	(*values)[key] = value
}

// heldServices are the ticket's app services by the limits its sandbox is held to now, false for a sandbox this agent
// did not set up.
func (d *Driver) heldServices(ticket string) (appServices, bool) {
	d.agentMu.Lock()
	defer d.agentMu.Unlock()
	limits, held := d.limits[ticket]
	return appServices{ticket: ticket, limits: limits, images: d.serviceImages[ticket], controlGroup: d.controlGroup(d.containerIDs[ticket]), ownMemory: d.ownMemory[ticket]}, held
}
