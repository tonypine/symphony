package githubrunner

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/docker"
)

// A Linux VM's jobs share its memory with its tickets' runs, by one rule: each is guaranteed its reserve and may use
// whatever the others leave. The runs' keeper divides it (agent/memory.go) and has the jobs' containers in the runs' control
// group (docker.WorkSlice). A job of a Symphony that does not say how much there is to share has a fixed limit.

// SharedMemory is a Machine whose runners share the VM's memory with the tickets' runs.
type SharedMemory interface {
	// GiveMemory has runner id work by memory from now on.
	GiveMemory(ctx context.Context, id string, memory sandbox.MemoryShare) error
	// HasOwnMemory says whether runner id was made before the runners were held together with the runs, and is not held with
	// them. One that is gone has none.
	HasOwnMemory(ctx context.Context, id string) (bool, error)
	// UsedByRunnerMB is what each runner held together with the runs uses, in MB, by its id.
	UsedByRunnerMB(ctx context.Context) (map[string]int, error)
}

var _ SharedMemory = (*Containers)(nil)

// SharesMemory is whether the machine's runners share the VM's memory with the runs.
func (r *Runners) SharesMemory() bool {
	_, shares := r.Machine.(SharedMemory)
	return shares
}

// ListRunning are the runners that run, sorted. The machine is asked only until its runners were listed once.
func (r *Runners) ListRunning(ctx context.Context) ([]string, error) {
	if running := r.runningNow.Load(); running != nil {
		return slices.Clone(*running), nil
	}
	found, err := r.Machine.List(ctx)
	if err != nil {
		return nil, fmt.Errorf("the GitHub runners could not be read: %w", err)
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, runner := range found {
		if runner.Running && !r.starting[runner.ID] {
			set(&r.running, runner.ID, true)
		}
	}
	r.listed = true
	r.noteAtWork()
	return slices.Sorted(maps.Keys(r.running)), nil
}

// GiveMemory has runner id work by memory from now on.
func (r *Runners) GiveMemory(ctx context.Context, id string, memory sandbox.MemoryShare) error {
	machine, shares := r.Machine.(SharedMemory)
	if !shares {
		return errSharesNoMemory
	}
	return machine.GiveMemory(ctx, id, memory)
}

// HasOwnMemory says whether runner id is not held together with the runs.
func (r *Runners) HasOwnMemory(ctx context.Context, id string) (bool, error) {
	machine, shares := r.Machine.(SharedMemory)
	if !shares {
		return true, errSharesNoMemory
	}
	return machine.HasOwnMemory(ctx, id)
}

// UsedByRunnerMB is what each runner held together with the runs uses, in MB, by its id.
func (r *Runners) UsedByRunnerMB(ctx context.Context) (map[string]int, error) {
	machine, shares := r.Machine.(SharedMemory)
	if !shares {
		return nil, errSharesNoMemory
	}
	return machine.UsedByRunnerMB(ctx)
}

var errSharesNoMemory = errors.New("this machine's GitHub runners share no memory")

// EndForMemory ends runner id, whose job uses usedMB, above the guaranteedMB guaranteed to it, once the VM has no memory left
// for its runs and jobs.
func (r *Runners) EndForMemory(ctx context.Context, id string, usedMB, guaranteedMB int) {
	r.end(ctx, id, fmt.Sprintf("The VM ran out of memory for its runs and GitHub jobs, and the job used the most above what is guaranteed to it: %d MB, of which %d MB are guaranteed.", usedMB, guaranteedMB))
}

// memoryArgs hold a container to mostMB with no swap, guaranteedMB of it kept for it.
func memoryArgs(mostMB, guaranteedMB int) []string {
	most := strconv.Itoa(mostMB) + "m"
	args := []string{"--memory", most, "--memory-swap", most}
	if guaranteedMB > 0 {
		args = append(args, "--memory-reservation", strconv.Itoa(guaranteedMB)+"m")
	}
	return args
}

// GiveMemory is SharedMemory.
func (c *Containers) GiveMemory(ctx context.Context, id string, memory sandbox.MemoryShare) error {
	_, err := run(ctx, nil, "docker", append(append([]string{"update"}, memoryArgs(memory.MostMB, memory.GuaranteedMB)...), containerName(id))...)
	return err
}

// HasOwnMemory is SharedMemory: Docker puts a container in the runs' group only as it makes it.
func (c *Containers) HasOwnMemory(ctx context.Context, id string) (bool, error) {
	parent, err := run(ctx, nil, "docker", "container", "inspect", "--format", "{{.HostConfig.CgroupParent}}", containerName(id))
	if err != nil {
		if strings.Contains(err.Error(), "No such") {
			return false, nil
		}
		return false, err
	}
	return strings.TrimSpace(parent) != docker.WorkSlice, nil
}

// UsedByRunnerMB is SharedMemory.
func (c *Containers) UsedByRunnerMB(ctx context.Context) (map[string]int, error) {
	listed, err := run(ctx, nil, "docker", "ps", "--no-trunc", "--filter", "label="+runnerLabel, "--format", `{{.Label "`+runnerLabel+`"}} {{.ID}}`)
	if err != nil {
		return nil, err
	}
	used := map[string]int{}
	for _, line := range strings.Split(strings.TrimSpace(listed), "\n") {
		if runner, container, found := strings.Cut(line, " "); found {
			if usedMB, read := docker.ReadUsedMB(c.controlGroup(container)); read {
				used[runner] = usedMB
			}
		}
	}
	return used, nil
}

func (c *Containers) controlGroup(container string) string {
	root := c.ControlGroups
	if root == "" {
		root = "/sys/fs/cgroup"
	}
	return docker.ControlGroup(root, container)
}

// runnerMemory is what is known of the memory of a running job: the folder of its container's control group, the most it
// was seen to use, in MB, and how many of its processes the system killed for memory. The group goes with the container, so
// both are read while the job runs (NoteUse).
type runnerMemory struct {
	folder string
	mostMB int
	kills  int
}

// watchMemoryOf has the memory of runner id, which runs in container, read at each NoteUse.
func (c *Containers) watchMemoryOf(id, container string) {
	c.memoryMu.Lock()
	defer c.memoryMu.Unlock()
	if c.memoryOf[id] == nil {
		set(&c.memoryOf, id, &runnerMemory{folder: c.controlGroup(container)})
	}
}

func (c *Containers) noteMemoryUse() {
	c.memoryMu.Lock()
	defer c.memoryMu.Unlock()
	for _, memory := range c.memoryOf {
		usedMB, _ := docker.ReadUsedMB(memory.folder)
		memory.mostMB = max(memory.mostMB, usedMB)
		if events, err := os.ReadFile(filepath.Join(memory.folder, "memory.events")); err == nil {
			kills, _ := docker.ParseMemoryKills(string(events))
			memory.kills = max(memory.kills, kills)
		}
	}
}

// findMemoryKill is what the system killed for memory of runner id, which ended, nil when nothing. isKilled is Docker's own
// word of it, which knows of one between the last look and the end. limitBytes and guaranteedBytes are its container's: one
// that was never seen used all of a limit of its own.
func (c *Containers) findMemoryKill(id string, isKilled bool, limitBytes, guaranteedBytes int64) *manifest.GitHubRunnerMemoryKill {
	c.memoryMu.Lock()
	defer c.memoryMu.Unlock()
	known := runnerMemory{}
	if watched := c.memoryOf[id]; watched != nil {
		known = *watched
	}
	if isKilled {
		known.kills = max(known.kills, 1)
	}
	if known.kills == 0 {
		return nil
	}
	if guaranteedBytes == 0 && known.mostMB == 0 {
		known.mostMB = int(limitBytes >> 20)
	}
	return &manifest.GitHubRunnerMemoryKill{Processes: known.kills, UsedMB: known.mostMB, GuaranteedMB: int(guaranteedBytes >> 20)}
}

func (c *Containers) forgetMemory(id string) {
	c.memoryMu.Lock()
	defer c.memoryMu.Unlock()
	delete(c.memoryOf, id)
}
