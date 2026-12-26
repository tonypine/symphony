package githubrunner

import (
	"archive/tar"
	"bytes"
	"context"
	"crypto/sha256"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/docker"
)

//go:embed Dockerfile
var dockerfile []byte

//go:embed start.sh
var startScript []byte

const (
	// runnerLabel holds a container's and a network's runner, and placeLabel a container's place (Containers).
	runnerLabel = "symphony.github-runner"
	placeLabel  = "symphony.github-place"
	// jobPIDs bounds the processes and threads of a job's container, its own Docker's included: a fork bomb stays in it.
	jobPIDs = 8192
	// sysbox is the runtime a job's container has a Docker under with no privilege on the VM (package linuxsetup).
	sysbox = "sysbox-runc"
)

// privateNetworks are what a job does not reach: the VM's other containers, the machines of the network the VM is in, the
// tailnet. The internet it does.
var privateNetworks = []string{"10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10", "169.254.0.0/16"}

// buildCommand is where a job has symphony-build, on its PATH.
const buildCommand = "/usr/local/bin/symphony-build"

// Containers runs a Linux host's jobs, each in a container of an image the host makes itself (Dockerfile), on a network of its own. It holds neither the VM's Docker nor anything else
// of the VM. What its Docker and its tools fetched stays in two volumes of the repository and the place, the lowest number
// no other runner of the host has: two jobs at once never share them.
type Containers struct {
	// Firewall is the host's iptables, and Interfaces the folder of the VM's network interfaces: /sys/class/net, but in
	// a test.
	Firewall   string
	Interfaces string
	// Runtime, Options and Program are sysbox's, none and GitHub's runner's, but in a test.
	Runtime string
	Options []string
	Program []string
	// SysboxFolders is where Sysbox keeps the folders it mounts in a container: /var/lib/sysbox, but in a test.
	SysboxFolders string
	// Disks is the folder of the jobs' disks (disks.go): /var/lib/symphony/github-disks, but in a test.
	Disks string
	// FileSystem is the size of the VM's disk and what is free of it, in GB: package machine's, but in a test.
	FileSystem func() (sizeGB, freeGB float64)
	// MountedUse is the use of the file system mounted at a path of the VM's, false when none is: package machine's, but in a
	// test.
	MountedUse func(path string) (manifest.DiskUse, bool)
	// WithoutDisks, a test's alone, has the volumes be plain ones, with no cap: it needs no loop device.
	WithoutDisks bool

	// AgentProgram is the agent's own program, which a job has as symphony-build (package buildstore); "" gives it none.
	AgentProgram string

	// starting is held by a start and by a removal: two starts would take the same place, and a start beside a removal could
	// take the place whose disks the removal is still taking down.
	starting sync.Mutex

	// disksOf are the disks of each runner the VM has, by its id (diskuse.go).
	disksMu sync.Mutex
	disksOf map[string][]*runnerDisk

	// ControlGroups is where the system has its control groups: /sys/fs/cgroup, but in a test.
	ControlGroups string
	// memoryOf is what is known of the memory of each runner the VM has, by its id (sharedmemory.go).
	memoryMu sync.Mutex
	memoryOf map[string]*runnerMemory
}

func (c *Containers) interfaces() string {
	if c.Interfaces != "" {
		return c.Interfaces
	}
	return "/sys/class/net"
}

func (c *Containers) sysboxFolders() string {
	if c.SysboxFolders != "" {
		return c.SysboxFolders
	}
	return "/var/lib/sysbox"
}

func (c *Containers) runtime() string {
	if c.Runtime != "" {
		return c.Runtime
	}
	return sysbox
}

func containerName(id string) string { return "symphony-github-" + id }

func image() string {
	sum := sha256.Sum256(append(append([]byte{}, dockerfile...), startScript...))
	return "symphony-github-runner:" + hex.EncodeToString(sum[:])[:12]
}

// Ready is Machine.
func (c *Containers) Ready(ctx context.Context) error {
	said, err := run(ctx, nil, "docker", "info", "--format", "{{json .Runtimes}}")
	if err != nil {
		return errors.New("its Docker does not answer")
	}
	if !strings.Contains(said, `"`+c.runtime()+`"`) {
		return errors.New("it was made before GitHub jobs: recreate it to run them")
	}
	return nil
}

// Prepare makes the image the containers are of, once for each version of it, and removes the older ones.
func (c *Containers) Prepare(ctx context.Context) error {
	if _, err := run(ctx, nil, "docker", "image", "inspect", image()); err == nil {
		return nil
	}
	folder, err := archive(map[string][]byte{"Dockerfile": dockerfile, "start.sh": startScript})
	if err != nil {
		return err
	}
	if _, err := run(ctx, folder, "docker", "build", "--quiet", "--tag", image(), "-"); err != nil {
		return fmt.Errorf("making the runner's image: %w", err)
	}
	older, _ := run(ctx, nil, "docker", "images", "--format", "{{.Repository}}:{{.Tag}}", "symphony-github-runner")
	for _, name := range strings.Fields(older) {
		if name != image() {
			// One a runner still uses stays until the next.
			_, _ = run(ctx, nil, "docker", "image", "rm", name)
		}
	}
	return nil
}

// Start is Machine.
func (c *Containers) Start(ctx context.Context, start Start) error {
	c.starting.Lock()
	defer c.starting.Unlock()
	place, err := c.freePlace(ctx)
	if err != nil {
		return err
	}
	name := containerName(start.ID)
	// What a start of it left that the agent's end cut short.
	if err := c.remove(ctx, start.ID); err != nil {
		return err
	}
	if _, err := run(ctx, nil, "docker", "network", "create", "--label", runnerLabel+"="+start.ID, name); err != nil {
		return err
	}
	if err := c.fence(ctx, name); err != nil {
		return fmt.Errorf("fencing it in: %w", err)
	}
	volumes := "symphony-github-" + start.Repository + "-" + strconv.Itoa(place)
	mounts := []string{"--mount", "type=volume,src=" + volumes + "-docker,dst=/var/lib/docker",
		"--mount", "type=volume,src=" + volumes + "-cache,dst=" + cacheMount}
	if !c.WithoutDisks {
		if mounts, err = c.attachDisks(ctx, start.ID, volumes, start.DiskGB); err != nil {
			return fmt.Errorf("its disks: %w", err)
		}
	}
	args := append([]string{"create", "--name", name, "--label", runnerLabel + "=" + start.ID, "--label", placeLabel + "=" + strconv.Itoa(place),
		"--runtime", c.runtime(), "--network", name, "--init", "--shm-size", "1g",
		// The VM's own name servers are on the private network the fence closes.
		"--dns", "1.1.1.1", "--dns", "8.8.8.8",
		"--pids-limit", strconv.Itoa(jobPIDs),
		// What it prints goes to the VM's disk, where the disk watch does not see it.
		"--log-driver", "json-file", "--log-opt", "max-size=10m", "--log-opt", "max-file=2",
		// The image has GitHub's program print its whole trace too, which buries what it says and rolls it out of the log.
		"--env", "ACTIONS_RUNNER_PRINT_LOG_TO_STDOUT=0"}, mounts...)
	// Its memory is limited and its CPUs are not: a job may use every core, and the kernel shares them evenly among the
	// containers that compete. One that shares the VM's memory is in the runs' control group (sharedmemory.go).
	if start.MemoryMB > 0 {
		args = append(append(args, memoryArgs(start.MemoryMB, start.GuaranteedMB)...), docker.GroupArgs(start.GuaranteedMB)...)
	}
	for _, variable := range cacheVariables {
		args = append(args, "--env", variable.name+"="+cacheMount+"/"+variable.folder)
	}
	args = append(append(args, c.Options...), image())
	program := c.Program
	if program == nil {
		program = []string{"/home/runner/run.sh"}
	}
	if _, err := run(ctx, nil, "docker", append(args, program...)...); err != nil {
		return err
	}
	configuration, err := archive(map[string][]byte{"symphony/configuration": []byte(start.Configuration)})
	if err != nil {
		return err
	}
	if _, err := run(ctx, configuration, "docker", "cp", "-", name+":/run"); err != nil {
		return err
	}
	if c.AgentProgram != "" {
		// A copy: a job's container has nothing of the VM's own.
		if _, err := run(ctx, nil, "docker", "cp", "--follow-link", c.AgentProgram, name+":"+buildCommand); err != nil {
			return err
		}
	}
	_, err = run(ctx, nil, "docker", "start", name)
	return err
}

func (c *Containers) freePlace(ctx context.Context) (int, error) {
	said, err := run(ctx, nil, "docker", "ps", "--all", "--filter", "label="+runnerLabel, "--format", `{{.Label "`+placeLabel+`"}}`)
	if err != nil {
		return 0, err
	}
	taken := map[string]bool{}
	for _, place := range strings.Fields(said) {
		taken[place] = true
	}
	place := 1
	for taken[strconv.Itoa(place)] {
		place++
	}
	return place, nil
}

// fenceRules keep what comes in on bridge, the runner's own network's, out of the VM itself (INPUT) and out of every private
// network (DOCKER-USER, which Docker passes what it forwards through first), whatever source address a packet says: a job's
// root may forge one. Each has the runner's name as its comment.
func fenceRules(name, bridge string) [][]string {
	rule := func(chain string, match ...string) []string {
		return append(append([]string{chain, "-i", bridge}, match...), "-m", "comment", "--comment", name, "-j", "DROP")
	}
	rules := [][]string{rule("INPUT")}
	for _, network := range privateNetworks {
		rules = append(rules, rule("DOCKER-USER", "-d", network))
	}
	return rules
}

// networkIDForm is a Docker network's id, whose first 12 characters name its bridge on the VM.
var networkIDForm = regexp.MustCompile(`^[0-9a-f]{12}`)

func (c *Containers) fence(ctx context.Context, name string) error {
	id, err := run(ctx, nil, "docker", "network", "inspect", "--format", "{{.Id}}", name)
	if err != nil {
		return err
	}
	if !networkIDForm.MatchString(strings.TrimSpace(id)) {
		return fmt.Errorf("its network's id names no bridge: %q", strings.TrimSpace(id))
	}
	bridge := "br-" + strings.TrimSpace(id)[:12]
	// iptables takes a name no interface has: a fence on it would keep nothing out.
	if _, err := os.Stat(filepath.Join(c.interfaces(), bridge)); err != nil {
		return fmt.Errorf("its network's bridge %s is not on the VM, so its fence would keep nothing out: %w", bridge, err)
	}
	for _, rule := range fenceRules(name, bridge) {
		if _, err := run(ctx, nil, c.Firewall, append([]string{"-w", "-I"}, rule...)...); err != nil {
			return err
		}
	}
	return nil
}

func (c *Containers) unfence(ctx context.Context, name string) error {
	for _, chain := range []string{"INPUT", "DOCKER-USER"} {
		listed, err := run(ctx, nil, c.Firewall, "-w", "-S", chain)
		if err != nil {
			return err
		}
		for _, line := range strings.Split(listed, "\n") {
			fields := strings.Fields(strings.ReplaceAll(line, `"`, ""))
			if len(fields) < 2 || fields[0] != "-A" || !strings.Contains(" "+strings.Join(fields, " ")+" ", " --comment "+name+" ") {
				continue
			}
			if _, err := run(ctx, nil, c.Firewall, append([]string{"-w", "-D"}, fields[1:]...)...); err != nil {
				return err
			}
		}
	}
	return nil
}

// runs says whether a container with this status of Docker's still runs its program. One being removed has ended: read as
// running, it had the agent refuse its update for a job that was over.
func runs(status string) bool {
	return status == "running" || status == "paused" || status == "restarting"
}

// List is Machine.
func (c *Containers) List(ctx context.Context) ([]Found, error) {
	ids, err := run(ctx, nil, "docker", "ps", "--all", "--quiet", "--filter", "label="+runnerLabel)
	if err != nil {
		return nil, err
	}
	found := []Found{}
	for _, container := range strings.Fields(ids) {
		said, err := run(ctx, nil, "docker", "container", "inspect", container)
		if err != nil {
			// Removed since it was listed.
			if strings.Contains(err.Error(), "No such") {
				continue
			}
			return nil, err
		}
		var inspected []struct {
			ID         string `json:"Id"`
			Config     struct{ Labels map[string]string }
			HostConfig struct{ Memory, MemoryReservation int64 }
			State      struct {
				Status    string
				ExitCode  int
				OOMKilled bool
			}
		}
		if err := json.Unmarshal([]byte(said), &inspected); err != nil || len(inspected) != 1 {
			return nil, errors.New("docker container inspect: unreadable")
		}
		state := inspected[0].State
		runner := Found{ID: inspected[0].Config.Labels[runnerLabel], Running: runs(state.Status), Status: state.ExitCode}
		if state.Status == "created" {
			// Its start goes on, or the agent ended in the middle of it.
			// The status says it broke: a container that never started did not end by itself.
			runner.Running, runner.Status, runner.Why = false, 1, "It was made and never started."
			found = append(found, runner)
			continue
		}
		if err := c.findDisks(ctx, runner.ID); err != nil {
			return nil, err
		}
		if runner.Running {
			c.watchMemoryOf(runner.ID, inspected[0].ID)
		} else {
			runner.MemoryKill = c.findMemoryKill(runner.ID, state.OOMKilled, inspected[0].HostConfig.Memory, inspected[0].HostConfig.MemoryReservation)
		}
		printed, err := readPrinted(ctx, container, runner.Running)
		runner.TookJob = printed.TookJob
		if !runner.Running {
			runner.Disks = c.measureEnd(ctx, runner.ID)
			runner.Output = printed.Last()
			if err != nil {
				runner.Output += "What it printed could not be read: " + err.Error()
			}
			switch {
			case state.ExitCode != 0 && state.OOMKilled:
				runner.Why = "The system ended it for memory."
			case state.ExitCode != 0:
				runner.Why = fmt.Sprintf("Its container ended with status %d.", state.ExitCode)
			}
		}
		found = append(found, runner)
	}
	return found, nil
}

// readPrinted reads container's log as ReadPrinted does.
func readPrinted(ctx context.Context, container string, isRunning bool) (*Printed, error) {
	said := &Printed{untilJob: isRunning}
	command := exec.CommandContext(ctx, "docker", "logs", container)
	command.WaitDelay = 5 * time.Second
	// One writer for both, so that one goroutine alone writes to it. Its errJobFound ends docker too.
	command.Stdout, command.Stderr = said, said
	if err := command.Run(); err != nil && !said.isDone() {
		return said, err
	}
	return said, nil
}

// AwaitEnd is Machine.
func (c *Containers) AwaitEnd(ctx context.Context, id string) error {
	_, err := run(ctx, nil, "docker", "wait", containerName(id))
	return err
}

// WrittenBytes is DiskMetered: all a job writes that is in neither of its disks, the size of each running container's own layer
// and of the folders Sysbox mounts in it. Docker and du walk their files for it.
func (c *Containers) WrittenBytes(ctx context.Context) (map[string]int64, error) {
	containers, err := run(ctx, nil, "docker", "ps", "--quiet", "--filter", "label="+runnerLabel)
	if err != nil {
		return nil, err
	}
	written := map[string]int64{}
	for _, container := range strings.Fields(containers) {
		said, err := run(ctx, nil, "docker", "container", "inspect", "--size", "--format", `{{index .Config.Labels "`+runnerLabel+`"}} {{.SizeRw}} {{.Id}}`, container)
		if err != nil {
			// Removed since it was listed.
			if strings.Contains(err.Error(), "No such") {
				continue
			}
			return nil, err
		}
		fields := strings.Fields(said)
		if len(fields) != 3 {
			return nil, fmt.Errorf("docker container inspect --size: %q", strings.TrimSpace(said))
		}
		layer, err := strconv.ParseInt(fields[1], 10, 64)
		if err != nil {
			return nil, fmt.Errorf("docker container inspect --size: %q: %w", strings.TrimSpace(said), err)
		}
		mounted, err := c.mountedBytes(ctx, fields[2])
		if err != nil {
			return nil, err
		}
		written[fields[0]] = layer + mounted
	}
	return written, nil
}

// sysboxsOwn are the kinds of folders Sysbox keeps for a container that hold nothing its job wrote: what it keeps of the
// image, and the devices it makes.
var sysboxsOwn = []string{"ro-anchors", "devices"}

// mountedFolders are the folders on the VM's disk that Sysbox mounts in the container of id, where a Docker, a containerd, a
// kubelet or a buildkit of the job's keeps its files: /var/lib/sysbox/kubelet/<id>. Docker counts none of them.
func (c *Containers) mountedFolders(id string) []string {
	found, _ := filepath.Glob(filepath.Join(c.sysboxFolders(), "*", id))
	return slices.DeleteFunc(found, func(folder string) bool {
		return slices.Contains(sysboxsOwn, filepath.Base(filepath.Dir(folder)))
	})
}

// mountedBytes is what the container of id holds in its mountedFolders. du follows no link a job made, and stays on the VM's
// own disk.
func (c *Containers) mountedBytes(ctx context.Context, id string) (int64, error) {
	folders := c.mountedFolders(id)
	if len(folders) == 0 {
		return 0, nil
	}
	said, err := run(ctx, nil, "du", append([]string{"-P", "-x", "-s", "-k"}, folders...)...)
	bytes, measured := int64(0), map[string]bool{}
	for _, line := range strings.Split(strings.TrimSpace(said), "\n") {
		size, folder, _ := strings.Cut(line, "\t")
		if kilobytes, err := strconv.ParseInt(strings.TrimSpace(size), 10, 64); err == nil {
			bytes += kilobytes << 10
			measured[folder] = true
		}
	}
	// du fails on a file the job removed as it was read, and has measured the rest. A folder it says nothing of is gone with
	// its container, or was not read.
	for _, folder := range c.mountedFolders(id) {
		if slices.Contains(folders, folder) && !measured[folder] {
			return 0, fmt.Errorf("%s could not be measured: %w", folder, errors.Join(err, ctx.Err()))
		}
	}
	return bytes, nil
}

// Remove is Machine. The volumes of the repository and the place stay, as the files of its disks do: the repository's next job
// starts from them, but for a disk the job filled. The runner's own volumes on those files, and their loop devices, go.
func (c *Containers) Remove(ctx context.Context, id string) error {
	c.starting.Lock()
	defer c.starting.Unlock()
	return c.remove(ctx, id)
}

// remove is Remove, with starting held.
func (c *Containers) remove(ctx context.Context, id string) error {
	name := containerName(id)
	if _, err := run(ctx, nil, "docker", "rm", "--force", name); err != nil && !strings.Contains(err.Error(), "No such") {
		return err
	}
	c.forgetMemory(id)
	if err := c.removeDisks(ctx, id); err != nil {
		return err
	}
	if err := c.unfence(ctx, name); err != nil {
		return err
	}
	if _, err := run(ctx, nil, "docker", "network", "rm", name); err != nil && !strings.Contains(err.Error(), "not found") {
		return err
	}
	return nil
}

// archive is files as a tar, for root alone.
func archive(files map[string][]byte) ([]byte, error) {
	var packed bytes.Buffer
	writer := tar.NewWriter(&packed)
	for path, text := range files {
		if err := writer.WriteHeader(&tar.Header{Name: path, Mode: 0o600, Size: int64(len(text))}); err != nil {
			return nil, err
		}
		if _, err := writer.Write(text); err != nil {
			return nil, err
		}
	}
	return packed.Bytes(), writer.Close()
}

// run runs a program and answers what it printed. Its error holds the last of what it said, never its arguments.
func run(ctx context.Context, stdin []byte, program string, args ...string) (string, error) {
	command := exec.CommandContext(ctx, program, args...)
	// A plugin docker started may keep its output open past docker's end.
	command.WaitDelay = 5 * time.Second
	if stdin != nil {
		command.Stdin = bytes.NewReader(stdin)
	}
	var output, failures bytes.Buffer
	command.Stdout, command.Stderr = &output, &failures
	if err := command.Run(); err != nil {
		said := strings.TrimSpace(failures.String())
		return output.String(), fmt.Errorf("%s %s: %w: %s", program, args[0], err, said[max(0, len(said)-2000):])
	}
	return output.String(), nil
}
