package jobvm

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log"
	"maps"
	"net"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/githubrunner"
	"github.com/tonypine/symphony/host_agent/internal/tart"
	"github.com/tonypine/symphony/host_agent/internal/vmusage"
)

// world is tart, launchctl, hdiutil and diskutil on a Mac, and the job VMs they run, held in memory: it records every
// command line and what went to its standard input, and answers as the real ones do for what this package asks.
type world struct {
	t  *testing.T
	mu sync.Mutex
	// lines are the command lines run, the program's base name first; stdins what each read, by its index.
	lines  []string
	stdins map[int]string
	vms    map[string]*guest
	// fence is what a VM's fence check prints of its gateway and GitHub; addresses are the Mac's own, which the check tries
	// too, and reached those it reaches.
	fence     string
	addresses []string
	reached   map[string]bool
	// listExtra is a line the VM's listing says beyond those asked of, as a job may make it say.
	listExtra string
	// uid, when set, is what `id -u` says of the desktop user in every VM (502 when not).
	uid string
	// filterStays: the recipe's network step ends well, yet the desktop user's packet filter stays.
	filterStays bool
	// fail makes the command lines that start with one of its keys fail.
	fail []string
	// deleting, when set, is told of a `tart delete` and holds it until release is closed.
	deleting chan string
	release  chan struct{}
	// holding, when set, is told of the first command line that holds hold, and holds it until let is closed.
	hold    string
	holding chan string
	let     chan struct{}
}

// guest is a VM tart holds: whether it runs, whether its desktop user logs in at boot and is at the desktop, whether
// GitHub's program is in it, and its runners.
type guest struct {
	state      string
	system     string
	autoLogin  bool
	atDesktop  bool
	installed  bool
	runners    map[string]*guestRunner
	bootstraps int
	// recipe are the steps of the job copy's recipe it went through, starter, program and guestAgent what they were
	// given. offline: its desktop user does not reach GitHub, as the set-up's packet filter would have it.
	recipe                       []string
	starter, program, guestAgent string
	offline                      bool
}

// guestRunner is a runner in a guest: its slot, its launchd job, whether that runs, its status ("" while it has none),
// what it printed and the configuration its folder got.
type guestRunner struct {
	slot          string
	job           string
	running       bool
	status        string
	log           string
	configuration string
	// stubborn: a process of it outlives its job and every KILL. undeletable: its folder holds what root's rm cannot
	// delete, so its removal fails with status 1 while the guest answers.
	stubborn    bool
	undeletable bool
}

const (
	defaultFence = "gateway 192.168.64.1\nroot mac blocked\nuser mac blocked\nuser github reached\n"
	image        = "ghcr.io/cirruslabs/macos-tahoe-xcode@sha256:71d9dc1d6c4614b7ecbb328753124912b43425fc8cf1c4085d7f352026df6601"
	secret       = "the-one-job-configuration-SECRET"
)

// newWorld is a Mac that runs one macOS VM of its own (a CI VM) and holds the set-up's copy and its job copy, made.
func newWorld(t *testing.T) *world {
	w := &world{t: t, stdins: map[int]string{}, vms: map[string]*guest{}, fence: defaultFence}
	w.vms["ci-macos"] = &guest{state: "running", system: "darwin", runners: map[string]*guestRunner{}}
	w.vms[tart.CopyName(image)] = &guest{state: "stopped", system: "darwin", offline: true, runners: map[string]*guestRunner{}}
	w.vms[jobCopy()] = &guest{state: "stopped", system: "darwin", autoLogin: true, installed: true, runners: map[string]*guestRunner{}}
	return w
}

// withoutJobCopy is w with no job copy.
func (w *world) withoutJobCopy() *world {
	delete(w.vms, jobCopy())
	return w
}

// machine is a Mac's job VMs in w, with settings, its folder a test's own and GitHub's program a folder of the test's.
func (w *world) machine(settings Settings) (*Machine, *bytes.Buffer) {
	w.t.Helper()
	dir := w.t.TempDir()
	program := filepath.Join(w.t.TempDir(), "program")
	if err := os.MkdirAll(filepath.Join(program, "bin"), 0o755); err != nil {
		w.t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(program, "run.sh"), []byte("#!/bin/sh\n"), 0o755); err != nil {
		w.t.Fatal(err)
	}
	if err := os.Symlink("../run.sh", filepath.Join(program, "bin", "run")); err != nil {
		w.t.Fatal(err)
	}
	var logs bytes.Buffer
	m := New(dir, "/opt/homebrew/bin/tart", image, log.New(&logs, "", 0))
	m.Run, m.UID, m.Path = w, 501, "/usr/bin:/bin"
	m.Program = func(context.Context) (string, error) { return program, nil }
	m.AgentProgram = filepath.Join(w.t.TempDir(), "symphony-agent")
	guestAgent := filepath.Join(w.t.TempDir(), "tart-guest-agent")
	if err := os.WriteFile(guestAgent, []byte("tart-guest-agent "+GuestAgentVersion), 0o755); err != nil {
		w.t.Fatal(err)
	}
	m.GuestAgent = func(context.Context) (string, error) { return guestAgent, nil }
	if err := os.WriteFile(m.AgentProgram, []byte("this agent's program"), 0o755); err != nil {
		w.t.Fatal(err)
	}
	m.Settings = func() Settings { return settings }
	m.Listen = func(string, string) (net.Listener, error) { return net.Listen("tcp", "127.0.0.1:0") }
	m.Stat = func(path string) (fs.FileInfo, error) { return os.Stat(os.Args[0]) }
	m.RootSetUID = func(fs.FileInfo) bool { return true }
	m.Softnet = fetched(w.t)
	m.FileDigest = func(string) (string, error) { return SoftnetProgramDigest, nil }
	m.GuestWait, m.RecoverWait, m.AnswerWithin, m.Poll, m.ListFor = time.Second, time.Second, time.Second, time.Millisecond, 0
	m.Sleep = func(time.Duration) { time.Sleep(time.Millisecond) }
	m.MacCores, m.MacMemoryMB = func() int { return 16 }, func() int { return 65536 }
	m.Addresses = func() ([]string, error) { return w.addresses, nil }
	// Answered by a Symphony that says nothing of the job VMs to keep: each goes with its last runner. A test of Keep says
	// otherwise.
	m.Keep(nil, time.Now())
	return m, &logs
}

// jobCopy is the job copy's name in a world: its set-up copy's, and its job starter the agent's program machine writes.
func jobCopy() string {
	sum := sha256.Sum256([]byte("this agent's program"))
	return JobCopyName(tart.CopyName(image), hex.EncodeToString(sum[:]))
}

// fetched is a fetch of the fence that answers a program of the test's at once.
func fetched(t *testing.T) func(context.Context) (string, error) {
	source := filepath.Join(t.TempDir(), SoftnetVersion, "softnet")
	return func(context.Context) (string, error) {
		if err := os.MkdirAll(filepath.Dir(source), 0o755); err != nil {
			return "", err
		}
		return source, os.WriteFile(source, []byte("softnet"), 0o755)
	}
}

func (w *world) Run(ctx context.Context, stdin io.Reader, program string, args ...string) (string, error) {
	var read []byte
	if stdin != nil {
		var err error
		if read, err = io.ReadAll(stdin); err != nil {
			return "", err
		}
	}
	w.mu.Lock()
	line := strings.Join(append([]string{filepath.Base(program)}, args...), " ")
	w.lines = append(w.lines, line)
	if stdin != nil {
		w.stdins[len(w.lines)-1] = string(read)
	}
	deleting, release := w.deleting, w.release
	holding, let := (chan string)(nil), w.let
	if w.hold != "" && strings.Contains(line, w.hold) {
		holding, w.hold = w.holding, ""
	}
	w.mu.Unlock()
	if holding != nil {
		holding <- line
		<-let
	}
	// A command whose time is over is killed before it did anything, as exec.CommandContext does.
	if errors.Is(ctx.Err(), context.DeadlineExceeded) {
		return "", fmt.Errorf("signal: killed: %w", ctx.Err())
	}
	if deleting != nil && len(args) == 2 && args[0] == "delete" {
		deleting <- args[1]
		<-release
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	for _, failing := range w.fail {
		if strings.HasPrefix(line, failing) {
			return "it failed", errors.New("exit status 1: it failed")
		}
	}
	switch filepath.Base(program) {
	case "tart":
		return w.tart(args, string(read))
	case "launchctl":
		return w.launchctl(args)
	case "hdiutil":
		if args[0] == "attach" {
			return "/dev/disk9          \t\n", nil
		}
		return "", nil
	case "diskutil":
		return "", nil
	}
	return "", fmt.Errorf("%s is not on this Mac", program)
}

func (w *world) tart(args []string, stdin string) (string, error) {
	switch args[0] {
	case "list":
		type listed struct {
			Name, State string
			Size        int
		}
		vms := []listed{}
		for name, vm := range w.vms {
			vms = append(vms, listed{name, vm.state, 81})
		}
		data, _ := json.Marshal(vms)
		return string(data), nil
	case "get":
		vm := w.vms[args[1]]
		if vm == nil {
			return "", fmt.Errorf("no VM %s", args[1])
		}
		return `{"OS":"` + vm.system + `","State":"` + vm.state + `"}`, nil
	case "clone":
		source := w.vms[args[1]]
		if source == nil {
			return "", fmt.Errorf("no VM %s", args[1])
		}
		if w.vms[args[2]] != nil {
			return "", fmt.Errorf("a VM %s is there", args[2])
		}
		w.vms[args[2]] = &guest{state: "stopped", system: source.system, autoLogin: source.autoLogin, installed: source.installed,
			recipe: slices.Clone(source.recipe), starter: source.starter, program: source.program, guestAgent: source.guestAgent,
			offline: source.offline, runners: map[string]*guestRunner{}}
		return "", nil
	case "set":
		return "", nil
	case "stop":
		if vm := w.vms[args[1]]; vm != nil {
			vm.state, vm.atDesktop = "stopped", false
		}
		return "", nil
	case "delete":
		if w.vms[args[1]] == nil {
			return "", fmt.Errorf("no VM %s", args[1])
		}
		delete(w.vms, args[1])
		return "", nil
	case "exec":
		command := args[1:]
		if command[0] == "-i" {
			command = command[1:]
		}
		vm := w.vms[command[0]]
		if vm == nil || vm.state != "running" {
			return "", fmt.Errorf("tart exec: the VM %s is not running", command[0])
		}
		return w.inGuest(vm, command[1:], stdin)
	}
	return "", fmt.Errorf("tart %s?", args[0])
}

func (w *world) inGuest(vm *guest, command []string, stdin string) (string, error) {
	line := strings.Join(command, " ")
	switch {
	case line == "/usr/bin/true", line == "/bin/sync", strings.HasPrefix(line, "/bin/test -d "+CacheVolume):
		return "", nil
	case line == "/usr/bin/sudo -n /sbin/shutdown -h now":
		vm.state, vm.atDesktop = "stopped", false
		return "", errors.New("the connection closed")
	case line == "/usr/bin/id -u "+DesktopUser:
		if w.uid != "" {
			return w.uid + "\n", nil
		}
		return "502\n", nil
	case line == "/usr/bin/sudo -n /bin/launchctl print gui/502":
		if vm.atDesktop {
			return "gui/502 = {...}", nil
		}
		return "", errors.New("Could not find domain for gui/502")
	case line == "/usr/bin/sudo -n "+agentProgram+" set-up":
		vm.recipe = append(vm.recipe, "set-up")
		return "", nil
	case line == "/usr/bin/sudo -n "+agentProgram+" desktop-user":
		vm.autoLogin = true
		vm.recipe = append(vm.recipe, "desktop-user")
		return "", nil
	case line == "/usr/bin/sudo -n "+agentProgram+" provision-desktop":
		vm.recipe = append(vm.recipe, "provision-desktop")
		return "", nil
	case line == "/usr/bin/sudo -n "+agentProgram+" "+CapabilitiesCommand:
		vm.recipe = append(vm.recipe, CapabilitiesCommand)
		return "a grant could not be read\n" + `{"xcode":"27.1","node":"22","macos-version":"26.2"}` + "\n", nil
	case line == "/usr/bin/sudo -n "+agentProgram+" "+vmusage.DiagnosticsCommand:
		return `[{"name":"mds_1.diag","text":"CPU limit"}]`, nil
	case len(command) > 5 && command[0] == "/bin/sh" && command[3] == "fence":
		said := w.fence
		for _, address := range command[6:] {
			if address != "192.168.64.1" {
				said += "user " + address + map[bool]string{true: " reached\n", false: " blocked\n"}[w.reached[address]]
			}
		}
		return said, nil
	case len(command) > 5 && command[2] == "/bin/sh" && command[3] == "-c":
		return w.script(vm, command[5], command[6:], stdin)
	}
	return "", fmt.Errorf("the guest has no %q", line)
}

func (w *world) script(vm *guest, what string, args []string, stdin string) (string, error) {
	switch what {
	case "cache":
		return "", nil
	case "home", "administrator", "grants", "approval":
		vm.recipe = append(vm.recipe, what)
		return "", nil
	case "network":
		vm.recipe, vm.offline = append(vm.recipe, what), vm.offline && w.filterStays
		return "", nil
	case "guest-agent":
		vm.recipe, vm.guestAgent = append(vm.recipe, what), stdin
		return "/opt/homebrew/Cellar/tart-guest-agent/0.14.1/bin/tart-guest-agent\n", nil
	case "internet":
		vm.recipe = append(vm.recipe, what)
		if vm.offline {
			said := "nc: connectx to github.com port 443 (tcp) failed: Connection refused"
			return said, errors.New("exit status 1: " + said)
		}
		return "Connection to github.com port 443 [tcp/https] succeeded!", nil
	case "starter":
		vm.recipe, vm.starter = append(vm.recipe, what), stdin
		return "", nil
	case "program":
		if stdin == "" {
			return "", errors.New("no tarball")
		}
		vm.recipe, vm.program, vm.installed = append(vm.recipe, what), stdin, true
		return "", nil
	case "launch":
		// user uid jobs id slot job script
		if !vm.installed {
			return "", errors.New("no runner program in the VM")
		}
		vm.runners[args[3]] = &guestRunner{slot: args[4], job: args[5], running: true, configuration: stdin}
		return "", nil
	case "list":
		// uid jobs id...: only the runners asked of are said.
		var said strings.Builder
		for _, id := range slices.Sorted(maps.Keys(vm.runners)) {
			if !slices.Contains(args[2:], id) {
				continue
			}
			runner := vm.runners[id]
			running, status := "no", runner.status
			if runner.running {
				running = "yes"
			}
			if status == "" {
				status = "-"
			}
			printed, took := "-", map[bool]string{true: "yes", false: "no"}[githubrunner.SaysItTookAJob(runner.log)]
			if runner.log != "" {
				printed = base64.StdEncoding.EncodeToString([]byte(runner.log[max(0, len(runner.log)-printedBytes):]))
			}
			fmt.Fprintf(&said, "runner %s %s %s %s %s\n", id, running, status, took, printed)
		}
		return said.String() + w.listExtra, nil
	case "unrecorded":
		// jobs id...: the runners' folders no id names go.
		for id := range vm.runners {
			if !slices.Contains(args[1:], id) {
				delete(vm.runners, id)
			}
		}
		return "", nil
	case "remove":
		if runner := vm.runners[args[2]]; runner != nil && runner.stubborn {
			said := "processes that carry SYMPHONY_JOB=" + args[2] + " still run: 812"
			return said, errors.New("exit status 3: " + said)
		}
		if runner := vm.runners[args[2]]; runner != nil && runner.undeletable {
			said := "rm: " + args[1] + "/runners/" + args[2] + "/kept: Operation not permitted"
			return said, errors.New("exit status 1: " + said)
		}
		delete(vm.runners, args[2])
		return "", nil
	}
	return "", fmt.Errorf("no script %s", what)
}

var labelOf = regexp.MustCompile(`<key>Label</key>\s*<string>([^<]+)</string>`)

func (w *world) launchctl(args []string) (string, error) {
	switch args[0] {
	case "bootstrap":
		text, err := os.ReadFile(args[2])
		if err != nil {
			return "", err
		}
		label := labelOf.FindStringSubmatch(string(text))
		name, ok := strings.CutPrefix(label[1], vmLabel)
		if !ok || w.vms[name] == nil {
			return "", fmt.Errorf("Bootstrap failed: 5: Input/output error")
		}
		vm := w.vms[name]
		vm.state, vm.atDesktop, vm.bootstraps = "running", vm.autoLogin, vm.bootstraps+1
		return "", nil
	case "bootout":
		name, ok := strings.CutPrefix(args[1], "gui/501/"+vmLabel)
		if vm := w.vms[name]; ok && vm != nil {
			vm.state, vm.atDesktop = "stopped", false
			return "", nil
		}
		return "", errors.New("Boot-out failed: 3: No such process")
	}
	return "", fmt.Errorf("launchctl %s?", args[0])
}

func (w *world) seen() string {
	w.mu.Lock()
	defer w.mu.Unlock()
	return strings.Join(w.lines, "\n")
}

func (w *world) count(prefix string) int {
	w.mu.Lock()
	defer w.mu.Unlock()
	n := 0
	for _, line := range w.lines {
		if strings.HasPrefix(line, prefix) {
			n++
		}
	}
	return n
}

func (w *world) vm(name string) *guest {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.vms[name]
}

func (w *world) runner(vm, id string) *guestRunner {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.vms[vm] == nil {
		return nil
	}
	return w.vms[vm].runners[id]
}

// end has runner id of vm end with status, having printed printed.
func (w *world) end(vm, id, status, printed string) {
	w.mu.Lock()
	defer w.mu.Unlock()
	runner := w.vms[vm].runners[id]
	runner.running, runner.status, runner.log = false, status, printed
}
