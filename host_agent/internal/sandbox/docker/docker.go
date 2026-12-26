// Package docker is the Linux host's sandbox driver: a ticket's sandbox is a container,
// symphony-sbx-<ticket>, from the run image, with the run's CPU and memory limits, its own volumes
// for what its runs leave (folders.go: the workspace /work, the home folder and /tmp) and its own internal network, whose only way out is the
// host agent's egress proxy on the network's gateway (HTTPS_PROXY). An internal network still
// reaches the host's own addresses, so a firewall fence (iptables, INPUT) lets the network reach
// the host only at the proxy; a host without iptables makes no sandbox. The packages a run installs
// come from the host's package cache, behind the proxy (packagecache), never from a shared folder; the
// runner's control socket is in a host folder per ticket, mounted at /run/symphony.
//
// The run image holds base tools only (images/run/Dockerfile), never the runner: the agent's runner
// cache (runnerrelease), a release per tree fetched from Symphony, is mounted read-only at
// /opt/symphony/runners, so a container made for one run starts the runner of the next run's tree
// too. The repositories' runtimes are installed once per host into its runtime cache (runtimes.go),
// before the sandbox starts, and mounted read-only as mise's shared installs. The run image is private: the host pulls it itself (images.go, with the credential Symphony
// hands over for that pull) before it makes a container, which never pulls. The container's own
// process only keeps it up; each run's runner is started in it with
// `docker exec -d -e NAME …`, its tree's bin/ first on the PATH, the values in the docker client's
// environment, so a credential is never in the container's config, on a command line or on disk.
// PruneImages removes the run images no container uses.
package docker

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/egress"
	"github.com/tonypine/symphony/host_agent/internal/heavy"
	"github.com/tonypine/symphony/host_agent/internal/packagecache"
	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/runtimecache"
	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

// Driver makes the sandboxes as containers through the machine's docker CLI.
type Driver struct {
	Proxy *egress.Proxy
	// AgentProgram is the agent's own program, which a sandbox has as symphony-build (package buildstore); "" gives it
	// none.
	AgentProgram string
	// ControlRoot holds a folder per ticket with the runner's control socket in it.
	ControlRoot string
	// ProxyPort is the egress proxy's port on each sandbox network's gateway.
	ProxyPort int
	// RunnerRoot is the agent's runner cache (runnerrelease.Cache), mounted read-only at
	// /opt/symphony/runners in every sandbox.
	RunnerRoot string
	// RuntimeRoot is the host's runtime cache (runtimes.go): the repositories' runtimes, installed
	// once per host, mounted read-only in every sandbox as mise's shared installs.
	RuntimeRoot string
	// StateRoot is the agent's own state folder: what it keeps past its end (unclosed.go).
	StateRoot string
	// Firewall is the host's iptables, which fences each sandbox network in.
	Firewall string
	// Systemctl is the host's systemctl, and ControlGroups the folder of its control groups, which hold the sandboxes that
	// share the host's memory together (memory.go).
	Systemctl     string
	ControlGroups string
	// StopWait is how long a sandbox taken back to its guaranteed memory is waited for to end (StopForMemory).
	StopWait time.Duration
	// AdapterRoot holds a folder per UI adapter and tree, mounted read-only at
	// /opt/symphony/adapters in every sandbox (adapters.go).
	AdapterRoot string
	// KVMDevice is the host's KVM device: when it opens, every sandbox is given it, for the run
	// image's Android emulator (adapters.go, Capabilities).
	KVMDevice string
	// Arch is the host's architecture, which picks its run image and its runner (the Docker
	// daemon's, asked once, when empty; runtime.GOARCH for the Android emulator's offer).
	Arch string
	// Log gets why the host offers no Android emulator (kvmOffer), when that changes.
	Log *log.Logger
	// DockerSocket is the Docker daemon's socket the run image is pulled through (PullImage):
	// DOCKER_HOST's Unix socket, else DefaultDockerSocket, when empty.
	DockerSocket string
	// PullStall is how long a run image pull may go without progress before it is cancelled
	// (download.StallTimeout when zero).
	PullStall time.Duration
	// CABundle is the system's roots and Symphony's own CA as one file (trust.Trust.WriteBundle),
	// when Symphony serves hosts with its own CA: mounted read-only in every sandbox at
	// sandboxCABundle and named in SSL_CERT_FILE, HEX_CACERTS_PATH, NODE_EXTRA_CA_CERTS and
	// GIT_SSL_CAINFO (Debian's git, on GnuTLS, never reads SSL_CERT_FILE), so the runner's calls to
	// Symphony and its clone and push over Symphony's git trust it. Empty: the run image's own bundle.
	CABundle string

	platformMu sync.Mutex
	platform   string

	runtimeMu sync.Mutex
	runtimes  *runtimecache.Cache

	agentMu        sync.Mutex
	androidReason  string
	agentServers   map[string]*uisession.Server
	serviceImages  map[string]*serviceImages
	adapterFetcher *adapterFetcher
	// passesChanged tells the agent to report (RunStart.Ended, as the last start gave it), and watched are
	// the servers whose runner is watched (unclosed.go).
	passesChanged func()
	watched       map[*uisession.Server]bool
	// limits are each ticket's, as its last run's spec says them (agentMu holds them, as its images).
	limits map[string]sandbox.Limits
	// memoryKills are each ticket's count when its last runner was started (StoppedForMemory), memoryStops the sandboxes
	// StopForMemory ended since, containerIDs each ticket's container, and ownMemory whether that is outside WorkSlice.
	memoryKills  map[string]int
	memoryStops  map[string]sandbox.MemoryStop
	containerIDs map[string]string
	ownMemory    map[string]bool

	// slowed is what SlowedDown answers, and memoryEvents the system's own notice of it (watchMemoryEvents).
	slowedOnce     sync.Once
	slowed         chan struct{}
	memoryEventsMu sync.Mutex
	memoryEvents   *os.File

	heavySteps heavy.Queue

	unclosedOnce sync.Once
	unclosed     *uisession.Unclosed
	// askedEvery and againEvery stand in for runnerAskedEvery and unclosedAgainEvery when set (unclosed.go):
	// a test's own, so no driver of another test reads them as they change.
	askedEvery, againEvery time.Duration
}

// The sandbox's side of its mounts.
const (
	workDir        = "/work"
	tmpDir         = "/tmp"
	controlDir     = "/run/symphony"
	controlSocket  = "control.sock"
	runnersDir     = "/opt/symphony/runners"
	controlTimeout = 10 * time.Second
	sharedMemory   = "1g"
)

// RunImageRepository is the repository of the run image (SymphonyElixir.BuildInfo.run_image/0),
// whose images PruneImages removes once no container uses them.
const RunImageRepository = "ghcr.io/tonypine/symphony-run"

// New is the driver with the host's folders: /run/symphony, those under /var/cache, the proxy on 3128.
func New(proxy *egress.Proxy) *Driver {
	return &Driver{
		Proxy:         proxy,
		ControlRoot:   "/run/symphony",
		ProxyPort:     3128,
		RunnerRoot:    "/var/cache/symphony-runners",
		RuntimeRoot:   "/var/cache/symphony-runtimes",
		StateRoot:     "/var/lib/symphony-agent",
		Firewall:      "iptables",
		Systemctl:     "systemctl",
		ControlGroups: "/sys/fs/cgroup",
		StopWait:      5 * time.Second,
		AdapterRoot:   "/var/cache/symphony-adapters",
		KVMDevice:     "/dev/kvm",
	}
}

var (
	_ sandbox.Driver       = (*Driver)(nil)
	_ sandbox.ImagePruner  = (*Driver)(nil)
	_ sandbox.MemoryKills  = (*Driver)(nil)
	_ sandbox.SharedMemory = (*Driver)(nil)
	_ sandbox.HeavySteps   = (*Driver)(nil)
)

// HeavySteps is sandbox.HeavySteps.
func (d *Driver) HeavySteps() *heavy.Queue { return &d.heavySteps }

func containerName(ticket string) string { return "symphony-sbx-" + ticket }
func networkName(ticket string) string   { return containerName(ticket) + "-net" }

// Create makes the ticket's container, its volumes and its network, or finds them; starts the
// container when it is not running, and sets its egress to spec's allowlist. A container it finds
// whose runner is not running is given its slot again (spec.Limits) and loses any app services an
// earlier run left.
func (d *Driver) Create(ctx context.Context, spec sandbox.Spec) (sandbox.Sandbox, error) {
	ticket := spec.SandboxKey()
	if err := sandbox.CheckName(ticket); err != nil {
		return sandbox.Sandbox{}, err
	}
	box := sandbox.Sandbox{Key: ticket}
	// A container is made from the run's image; a name starting with "-" would be read as a flag.
	if spec.Image == "" || strings.HasPrefix(spec.Image, "-") {
		return box, errors.New("the run spec names no image")
	}
	if _, err := exec.LookPath(d.Firewall); err != nil {
		return box, fmt.Errorf("no firewall (%s) to fence the sandbox's network in: %w", d.Firewall, err)
	}
	// The run's runtimes are in the host's cache before its sandbox starts: the sandbox cannot
	// download them.
	if err := d.fillRuntimes(ctx, spec.Image, spec.Manifest.Toolchain.Runtimes); err != nil {
		return box, err
	}
	container, err := d.inspect(ctx, ticket)
	if err != nil {
		return box, err
	}
	reused := container != nil
	// A sandbox made from another image (an older run image), or before what every sandbox now has
	// (a cache's mount, the package cache's address), is made again: what the ticket's runs left is in its
	// volumes (keptFolders), which stay. Not while its runner still answers (the agent restarted under a
	// live run): that run keeps the sandbox.
	if reused && container.outdated(spec.Image) {
		state, err := d.Health(ctx, box)
		if err != nil {
			return box, err
		}
		if state != sandbox.StateRunning {
			if err := moveFoldersToVolumes(ctx, ticket, spec.Image, container); err != nil {
				return box, fmt.Errorf("the ticket's sandbox has to be made again, and what its last runs left in it could not be kept: %w", err)
			}
			if _, err := run(ctx, nil, nil, "rm", "-f", containerName(ticket)); err != nil {
				return box, err
			}
			container, reused = nil, false
		}
	}
	if reused && !container.mounts(runnersDir) {
		return box, fmt.Errorf("sandbox %s was made before the runner cache was mounted in sandboxes: remove it, and its next run makes it again", ticket)
	}
	if reused && !container.mounts(miseSharedDir) {
		return box, fmt.Errorf("sandbox %s was made before the runtime cache was mounted in sandboxes: remove it, and its next run makes it again", ticket)
	}
	proxyAddress, err := d.listen(ctx, ticket, container == nil)
	if err != nil {
		return box, err
	}
	if container == nil {
		if err := d.create(ctx, spec, proxyAddress); err != nil {
			return box, err
		}
	}
	if container == nil || container.State.Status != "running" {
		// The control folder is on /run, a tmpfs a reboot clears: a stopped container's bind source
		// may be gone, and Docker refuses to start it without one.
		if container != nil {
			if err := sharedDir(d.ControlRoot, filepath.Join(d.ControlRoot, ticket)); err != nil {
				return box, err
			}
		}
		if _, err := run(ctx, nil, nil, "start", containerName(ticket)); err != nil {
			return box, err
		}
		if container, err = d.inspect(ctx, ticket); err != nil {
			return box, err
		}
		if container == nil {
			return box, fmt.Errorf("container %s is gone", containerName(ticket))
		}
		if err := forgetEndedProcesses(ctx, box); err != nil {
			return box, err
		}
	}
	d.agentMu.Lock()
	set(&d.containerIDs, ticket, container.ID)
	set(&d.ownMemory, ticket, container.HostConfig.CgroupParent != WorkSlice)
	d.agentMu.Unlock()
	// A container found, not made, may still be on the part of its slot an earlier run's app
	// services left it, or have services of its own left over: they go, and it has its slot back.
	// Not while its runner still answers (the agent restarted under a live run): those services
	// are the run's.
	if reused {
		state, err := d.Health(ctx, box)
		if err != nil {
			return box, err
		}
		if state != sandbox.StateRunning {
			if err := (appServices{ticket: ticket, limits: spec.Limits, controlGroup: d.controlGroup(container.ID)}).Stop(ctx); err != nil {
				return box, err
			}
		}
	} else if spec.Limits.SharedBy > 1 {
		if err := setStopsWhole(d.controlGroup(container.ID), true); err != nil {
			return box, err
		}
	}
	address := container.address(networkName(ticket))
	if address == "" {
		return box, fmt.Errorf("container %s has no address on %s", containerName(ticket), networkName(ticket))
	}
	d.Proxy.Allow(address, spec.Allowlist())
	if err := d.serveAgentSocket(ticket, spec); err != nil {
		return box, err
	}
	return box, nil
}

// listen makes the ticket's network when asked to, has the proxy listen on its gateway, and fences
// the network in: it reaches the host only at the proxy.
func (d *Driver) listen(ctx context.Context, ticket string, makeNetwork bool) (string, error) {
	network := networkName(ticket)
	addresses, err := d.addresses(ctx, network)
	if err != nil {
		return "", err
	}
	if addresses == nil && makeNetwork {
		if _, err := run(ctx, nil, nil, "network", "create", "--internal", "--label", "symphony.ticket="+ticket, network); err != nil {
			return "", err
		}
		if addresses, err = d.addresses(ctx, network); err != nil {
			return "", err
		}
	}
	if addresses == nil {
		return "", fmt.Errorf("network %s is gone", network)
	}
	proxyAddress, err := d.Proxy.Listen(net.JoinHostPort(addresses.gateway, strconv.Itoa(d.ProxyPort)))
	if err != nil {
		return "", err
	}
	_, port, _ := net.SplitHostPort(proxyAddress)
	if err := d.fence(ctx, ticket, *addresses, port); err != nil {
		return "", fmt.Errorf("fencing %s in: %w", network, err)
	}
	return proxyAddress, nil
}

// fenceRules are the INPUT rules of the ticket's network: to the proxy, accepted; anything else
// to the host, dropped. Each carries the sandbox's name as its comment.
func fenceRules(ticket string, addresses networkAddresses, port string) [][]string {
	comment := []string{"-m", "comment", "--comment", containerName(ticket)}
	accept := append([]string{"-s", addresses.subnet, "-d", addresses.gateway, "-p", "tcp", "--dport", port}, comment...)
	drop := append([]string{"-s", addresses.subnet}, comment...)
	return [][]string{append(accept, "-j", "ACCEPT"), append(drop, "-j", "DROP")}
}

// fence puts the ticket's rules first in INPUT, accept above drop; rules already there are kept.
func (d *Driver) fence(ctx context.Context, ticket string, addresses networkAddresses, port string) error {
	rules := fenceRules(ticket, addresses, port)
	present := true
	for _, rule := range rules {
		if _, err := runProgram(ctx, d.Firewall, nil, nil, append([]string{"-w", "-C", "INPUT"}, rule...)...); err != nil {
			present = false
		}
	}
	if present {
		return nil
	}
	if err := d.unfence(ctx, ticket); err != nil {
		return err
	}
	// Each goes first: the drop, then the accept above it.
	for i := len(rules) - 1; i >= 0; i-- {
		if _, err := runProgram(ctx, d.Firewall, nil, nil, append([]string{"-w", "-I", "INPUT", "1"}, rules[i]...)...); err != nil {
			return err
		}
	}
	return nil
}

// unfence deletes every INPUT rule whose comment is the ticket's sandbox.
func (d *Driver) unfence(ctx context.Context, ticket string) error {
	listing, err := runProgram(ctx, d.Firewall, nil, nil, "-w", "-S", "INPUT")
	if err != nil {
		return err
	}
	for _, line := range strings.Split(string(listing), "\n") {
		fields := strings.Fields(line)
		if len(fields) < 2 || fields[0] != "-A" || !commentIs(fields, containerName(ticket)) {
			continue
		}
		fields[0] = "-D"
		if _, err := runProgram(ctx, d.Firewall, nil, nil, append([]string{"-w"}, fields...)...); err != nil {
			return err
		}
	}
	return nil
}

func commentIs(fields []string, comment string) bool {
	for i := 0; i+1 < len(fields); i++ {
		if fields[i] == "--comment" && strings.Trim(fields[i+1], `"`) == comment {
			return true
		}
	}
	return false
}

func (d *Driver) create(ctx context.Context, spec sandbox.Spec, proxyAddress string) error {
	ticket := spec.SandboxKey()
	if err := createVolumes(ctx, ticket, keptFolders); err != nil {
		return err
	}
	// Only the host's root reaches the folders; inside, the runner's user (whose uid the host
	// does not know) must be able to write in them.
	control := filepath.Join(d.ControlRoot, ticket)
	if err := sharedDir(d.ControlRoot, control); err != nil {
		return err
	}
	proxy := "http://" + proxyAddress
	args := []string{
		"create", "--name", containerName(ticket), "--label", "symphony.ticket=" + ticket,
		"--init", "--security-opt", "no-new-privileges",
		// A browser a test drives (Chromium, Playwright) keeps its pages in /dev/shm: Docker's
		// 64 MB crashes it. It counts against the memory limit, as any tmpfs does.
		"--shm-size", sharedMemory,
	}
	args = append(append(args, limitArgs(spec.Limits)...), GroupArgs(spec.Limits.MemoryReservationMB)...)
	args = append(args,
		"--network", networkName(ticket),
		"--mount", "type=bind,src="+control+",dst="+controlDir,
	)
	for _, folder := range keptFolders {
		args = append(args, folder.mountArgs(ticket)...)
	}
	if err := os.MkdirAll(d.AdapterRoot, 0o755); err != nil {
		return err
	}
	args = append(args, "--mount", "type=bind,src="+d.AdapterRoot+",dst="+adaptersDir+",readonly")
	if err := os.MkdirAll(d.RunnerRoot, 0o755); err != nil {
		return err
	}
	args = append(args, "--mount", "type=bind,src="+d.RunnerRoot+",dst="+runnersDir+",readonly")
	runtimeCache := d.runtimeCache()
	if err := runtimeCache.Prepare(); err != nil {
		return err
	}
	args = append(args, d.runtimeMountArgs(runtimeCache)...)
	args = append(args, d.caBundleArgs()...)
	args = append(args, d.kvmArgs()...)
	if d.AgentProgram != "" {
		args = append(args, "--mount", "type=bind,src="+d.AgentProgram+",dst="+buildCommand+",readonly")
	}
	for _, variable := range sandbox.ProxyEnvironment(proxy) {
		args = append(args, "-e", variable)
	}
	args = append(args,
		"-e", packagecache.Environment(proxy),
		// The sandbox's temp folder, named as the macOS sandbox names its own: a run reads
		// $TMPDIR for where it may write the files it attaches to the ticket.
		"-e", "TMPDIR="+tmpDir,
		// The runner clones the ticket's repository into the volume, so a sandbox made again (a
		// newer run image) keeps its work, commits not yet pushed included.
		"-e", "SYMPHONY_WORKSPACE="+workDir,
		"--pull", "never", "--workdir", workDir, "--entrypoint", "sleep", spec.Image, "infinity")
	_, err := run(ctx, nil, nil, args...)
	return err
}

// buildCommand is where a sandbox has symphony-build, on its PATH.
const buildCommand = "/usr/local/bin/symphony-build"

// sandboxCABundle is where a sandbox reads CABundle.
const sandboxCABundle = "/opt/symphony/ca-bundle.pem"

// caBundleArgs mount CABundle and name it, when there is one.
func (d *Driver) caBundleArgs() []string {
	if d.CABundle == "" {
		return nil
	}
	return []string{
		"--mount", "type=bind,src=" + d.CABundle + ",dst=" + sandboxCABundle + ",readonly",
		"-e", "SSL_CERT_FILE=" + sandboxCABundle, "-e", "HEX_CACERTS_PATH=" + sandboxCABundle, "-e", "NODE_EXTRA_CA_CERTS=" + sandboxCABundle,
		"-e", "GIT_SSL_CAINFO=" + sandboxCABundle,
	}
}

// LockfileCacheRoot is where the agents before the package cache kept a folder per lockfile hash, which sandboxes mounted.
const LockfileCacheRoot = "/var/cache/symphony"

var lockfileHash = regexp.MustCompile(`^[0-9a-f]{64}$`)

// RemoveLockfileCaches removes the per-lockfile folders of root (LockfileCacheRoot), and root when nothing else is in it.
func RemoveLockfileCaches(root string) error {
	entries, err := os.ReadDir(root)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	left := false
	for _, entry := range entries {
		if !entry.IsDir() || !lockfileHash.MatchString(entry.Name()) {
			left = true
			continue
		}
		if err := os.RemoveAll(filepath.Join(root, entry.Name())); err != nil {
			return err
		}
	}
	if left {
		return nil
	}
	return os.Remove(root)
}

// sharedDir makes dir, open to every user, under root, open only to the host's root.
func sharedDir(root, dir string) error {
	if err := os.MkdirAll(root, 0o700); err != nil {
		return err
	}
	if err := os.Chmod(root, 0o700); err != nil {
		return err
	}
	if err := os.MkdirAll(dir, 0o777); err != nil {
		return err
	}
	return os.Chmod(dir, 0o777)
}

// StartRunner writes the spec into the container, readable only by the runner's user, and starts
// the runner of start.RunnerTree on it in the background with start.Env, from the mounted cache.
func (d *Driver) StartRunner(ctx context.Context, box sandbox.Sandbox, start sandbox.RunStart) error {
	if err := sandbox.CheckName(box.Key); err != nil {
		return err
	}
	if err := runnerrelease.CheckTree(start.RunnerTree); err != nil {
		return err
	}
	if err := runnerrelease.CheckClaudeCodeVersion(start.ClaudeCodeVersion); err != nil {
		return err
	}
	names := make([]string, 0, len(start.Env))
	for name := range start.Env {
		if !sandbox.IsVariableName(name) {
			return fmt.Errorf("%q is not a variable name", name)
		}
		names = append(names, name)
	}
	sort.Strings(names)
	d.agentMu.Lock()
	d.passesChanged = start.Ended
	before := d.agentServers[box.Key]
	d.agentMu.Unlock()
	if runs, err := d.runnerRuns(ctx, box.Key); err != nil {
		return fmt.Errorf("whether the sandbox's last runner still runs: %w", err)
	} else if !runs {
		// The runner before this one is gone: its passes are taken before this one opens any.
		go d.unclosedPasses().End(before, before.Untold())
	}
	d.startCountingMemoryKills(ctx, box.Key)
	container := containerName(box.Key)
	written, err := run(ctx, nil, start.Spec, "exec", "-i", container, "sh", "-c", `umask 077 && f=$(mktemp) && cat > "$f" && echo "$f"`)
	if err != nil {
		return fmt.Errorf("writing the spec: %w", err)
	}
	specPath := strings.TrimSpace(string(written))
	if !strings.HasPrefix(specPath, "/") {
		return fmt.Errorf("writing the spec: no path came back")
	}
	args := []string{"exec", "-d"}
	env := clientEnv(names)
	for _, name := range names {
		args = append(args, "-e", name)
		env = append(env, name+"="+start.Env[name])
	}
	args = append(args, container, "sh", "-c", runnerScript, "runner", runnersDir+"/"+start.RunnerTree,
		runnersDir+"/"+runnerrelease.ClaudeCodeFolder(start.ClaudeCodeVersion), "start", "--spec", specPath, "--control", controlDir+"/"+controlSocket)
	if _, err := run(ctx, env, nil, args...); err != nil {
		return fmt.Errorf("starting the runner: %w", err)
	}
	return nil
}

// runnerScript copies the runtime cache's version lists into the sandbox user's mise cache
// (runtimes.go: mise then resolves the run's runtime versions to the ones the host installed,
// offline), puts the release's bin/ ($1), then Claude Code's ($2), first on the image's PATH, so
// symphony_runner and claude are on it for the runner and what it starts (the image holds no Claude
// Code), turns Claude Code's own updater off (the version is Symphony's pin, read-only), and runs
// the runner with the rest of the arguments.
const runnerScript = `mkdir -p "$HOME/.cache/mise" && cp -R ` + miseSharedDir + `/versions/. "$HOME/.cache/mise/" 2>/dev/null; ` +
	`release="$1"; claude="$2"; shift 2; PATH="$release/bin:$claude/bin:$PATH"; DISABLE_AUTOUPDATER=1; export PATH DISABLE_AUTOUPDATER; exec symphony_runner "$@"`

// PruneImages removes the run images (RunImageRepository) no container uses and keep does not name:
// a host keeps only the images its sandboxes run.
func (d *Driver) PruneImages(ctx context.Context, keep []string) error {
	listed, err := run(ctx, nil, nil, "image", "ls", "--format", "{{.Repository}}:{{.Tag}}", RunImageRepository)
	if err != nil {
		return err
	}
	used, err := run(ctx, nil, nil, "ps", "-a", "--format", "{{.Image}}")
	if err != nil {
		return err
	}
	kept := map[string]bool{}
	for _, image := range append(append([]string(nil), keep...), strings.Fields(string(used))...) {
		kept[image] = true
	}
	var removed []error
	for _, image := range strings.Fields(string(listed)) {
		if kept[image] || strings.HasSuffix(image, ":<none>") {
			continue
		}
		if _, err := run(ctx, nil, nil, "image", "rm", image); err != nil && !isMissing(err) {
			removed = append(removed, err)
		}
	}
	return errors.Join(removed...)
}

// clientEnv is the agent's environment for the docker client, without the variables passed to
// the runner: the runner's come only from the run.
func clientEnv(passed []string) []string {
	skip := map[string]bool{}
	for _, name := range passed {
		skip[name] = true
	}
	var env []string
	for _, variable := range os.Environ() {
		name, _, _ := strings.Cut(variable, "=")
		if !skip[name] {
			env = append(env, variable)
		}
	}
	return env
}

// Deliver writes message as one line of JSON to the runner's control socket.
func (d *Driver) Deliver(ctx context.Context, box sandbox.Sandbox, message sandbox.ControlMessage) error {
	if err := sandbox.CheckName(box.Key); err != nil {
		return err
	}
	connection, err := d.dialControl(ctx, box.Key)
	if err != nil {
		return err
	}
	return write(connection, message)
}

// dialControl connects to the socket in the ticket's own control folder, and to no other: every sandbox's user is
// the same one to the host, so who answers would not tell two tickets apart.
func (d *Driver) dialControl(ctx context.Context, ticket string) (net.Conn, error) {
	ctx, cancel := context.WithTimeout(ctx, controlTimeout)
	defer cancel()
	return sandbox.DialControlIn(ctx, d.ControlRoot, ticket, controlSocket)
}

func write(connection net.Conn, message sandbox.ControlMessage) error {
	defer connection.Close()
	line, err := json.Marshal(message)
	if err != nil {
		return err
	}
	_ = connection.SetWriteDeadline(time.Now().Add(controlTimeout))
	_, err = connection.Write(append(line, '\n'))
	return err
}

// Stop tells the runner to stop; the container and its workspace stay. With no runner listening
// there is nothing to stop.
func (d *Driver) Stop(ctx context.Context, box sandbox.Sandbox) error {
	if err := sandbox.CheckName(box.Key); err != nil {
		return err
	}
	connection, err := d.dialControl(ctx, box.Key)
	if err != nil {
		return nil
	}
	return write(connection, sandbox.ControlMessage{Type: sandbox.ControlStop})
}

// Remove tells the runner to cancel, then deletes the container, its app services, its network, its
// volumes and its control folder, and takes its egress away. The host's caches stay: other tickets share them.
func (d *Driver) Remove(ctx context.Context, box sandbox.Sandbox) error {
	ticket := box.Key
	if err := sandbox.CheckName(ticket); err != nil {
		return err
	}
	if connection, err := d.dialControl(ctx, ticket); err == nil {
		_ = write(connection, sandbox.ControlMessage{Type: sandbox.ControlCancel})
	}
	d.closeAgentSocket(ticket)
	container, err := d.inspect(ctx, ticket)
	if err != nil {
		return err
	}
	if container != nil {
		if address := container.address(networkName(ticket)); address != "" {
			d.Proxy.Forget(address)
		}
	}
	// Services that would not go do not keep the rest: what is left is removed, and the error said.
	servicesErr := (appServices{ticket: ticket}).removeServices(ctx)
	removals := [][]string{
		{"rm", "-f", "-v", containerName(ticket)},
		{"rm", "-f", carrierName(ticket)},
		{"network", "rm", networkName(ticket)},
	}
	for _, folder := range keptFolders {
		removals = append(removals, []string{"volume", "rm", folder.volume(ticket)})
	}
	for _, args := range removals {
		if _, err := run(ctx, nil, nil, args...); err != nil && !isMissing(err) {
			return errors.Join(servicesErr, err)
		}
	}
	if _, err := exec.LookPath(d.Firewall); err == nil {
		if err := d.unfence(ctx, ticket); err != nil {
			return errors.Join(servicesErr, err)
		}
	}
	return errors.Join(servicesErr, os.RemoveAll(filepath.Join(d.ControlRoot, ticket)))
}

// Health is missing without a container, stopped when it does not run, running when a runner
// listens on its control socket or its process is there, else idle.
func (d *Driver) Health(ctx context.Context, box sandbox.Sandbox) (sandbox.State, error) {
	if err := sandbox.CheckName(box.Key); err != nil {
		return "", err
	}
	container, err := d.inspect(ctx, box.Key)
	if err != nil {
		return "", err
	}
	switch {
	case container == nil:
		return sandbox.StateMissing, nil
	case container.State.Status != "running":
		return sandbox.StateStopped, nil
	}
	connection, err := d.dialControl(ctx, box.Key)
	if err == nil {
		connection.Close()
		return sandbox.StateRunning, nil
	}
	// A refused connection is no proof that the runner is gone: a paused or busy machine leaves its backlog full.
	switch runs, err := d.runnerRuns(ctx, box.Key); {
	case err != nil:
		return "", err
	case runs:
		return sandbox.StateRunning, nil
	}
	return sandbox.StateIdle, nil
}

type containerState struct {
	ID     string `json:"Id"`
	Config struct {
		Image string   `json:"Image"`
		Env   []string `json:"Env"`
	} `json:"Config"`
	State struct {
		Status    string `json:"Status"`
		OOMKilled bool   `json:"OOMKilled"`
	} `json:"State"`
	HostConfig struct {
		CgroupParent string `json:"CgroupParent"`
	} `json:"HostConfig"`
	Mounts []struct {
		Type        string `json:"Type"`
		Source      string `json:"Source"`
		Destination string `json:"Destination"`
	} `json:"Mounts"`
	NetworkSettings struct {
		Networks map[string]struct {
			IPAddress string `json:"IPAddress"`
		} `json:"Networks"`
	} `json:"NetworkSettings"`
}

// mounts says whether the container has a mount at destination.
func (c containerState) mounts(destination string) bool {
	for _, mount := range c.Mounts {
		if mount.Destination == destination {
			return true
		}
	}
	return false
}

// outdated says whether the container was made from another image than image, or lacks a mount or
// the variable every sandbox now has. One that lacks only a volume of keptFolders stays until it is made again for
// another reason: moveFoldersToVolumes fills them then. One without the variable may mount a folder that
// RemoveLockfileCaches removed, and Docker starts no container whose bind source is gone.
func (c containerState) outdated(image string) bool {
	return c.Config.Image != image || !c.mounts(runnersDir) || !c.mounts(miseSharedDir) || !c.hasVariable(packagecache.Variable)
}

func (c containerState) hasVariable(name string) bool {
	return slices.ContainsFunc(c.Config.Env, func(variable string) bool { return strings.HasPrefix(variable, name+"=") })
}

func (c containerState) address(network string) string {
	return c.NetworkSettings.Networks[network].IPAddress
}

// inspect is the ticket's container, nil when there is none.
func (d *Driver) inspect(ctx context.Context, ticket string) (*containerState, error) {
	output, err := run(ctx, nil, nil, "container", "inspect", containerName(ticket))
	if isMissing(err) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var containers []containerState
	if err := json.Unmarshal(output, &containers); err != nil || len(containers) != 1 {
		return nil, fmt.Errorf("docker container inspect %s: unreadable", containerName(ticket))
	}
	return &containers[0], nil
}

// networkAddresses are a sandbox network's IPv4 gateway and subnet.
type networkAddresses struct {
	gateway string
	subnet  string
}

// addresses are the network's addresses, nil when there is no such network.
func (d *Driver) addresses(ctx context.Context, network string) (*networkAddresses, error) {
	output, err := run(ctx, nil, nil, "network", "inspect", network)
	if isMissing(err) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var networks []struct {
		IPAM struct {
			Config []struct {
				Subnet  string `json:"Subnet"`
				Gateway string `json:"Gateway"`
			} `json:"Config"`
		} `json:"IPAM"`
	}
	if err := json.Unmarshal(output, &networks); err != nil || len(networks) != 1 {
		return nil, fmt.Errorf("docker network inspect %s: unreadable", network)
	}
	for _, config := range networks[0].IPAM.Config {
		ip := net.ParseIP(config.Gateway)
		_, subnet, err := net.ParseCIDR(config.Subnet)
		if ip != nil && ip.To4() != nil && err == nil {
			return &networkAddresses{gateway: config.Gateway, subnet: subnet.String()}, nil
		}
	}
	return nil, fmt.Errorf("network %s has no IPv4 gateway and subnet", network)
}

// commandError is a command that failed, with what it said on stderr.
type commandError struct {
	program string
	command string
	err     error
	stderr  string
}

func (e *commandError) Error() string {
	return fmt.Sprintf("%s %s: %v: %s", e.program, e.command, e.err, e.stderr)
}

func (e *commandError) Unwrap() error { return e.err }

// isMissing says whether err is docker saying the object is not there.
func isMissing(err error) bool {
	var failed *commandError
	if !errors.As(err, &failed) {
		return false
	}
	// Docker words it "No such container" but "no such volume".
	said := strings.ToLower(failed.stderr)
	return strings.Contains(said, "no such") || strings.Contains(said, "not found")
}

// run runs docker with args, env (nil: the agent's) and stdin, and answers its standard output.
// The error names the subcommand only: a command line is not logged.
func run(ctx context.Context, env []string, stdin []byte, args ...string) ([]byte, error) {
	return runProgram(ctx, "docker", env, stdin, args...)
}

// runProgram runs program as run runs docker.
func runProgram(ctx context.Context, program string, env []string, stdin []byte, args ...string) ([]byte, error) {
	command := exec.CommandContext(ctx, program, args...)
	command.Env = env
	// A plugin docker started may keep its output open past docker's end.
	command.WaitDelay = 5 * time.Second
	if stdin != nil {
		command.Stdin = bytes.NewReader(stdin)
	}
	var stdout, stderr bytes.Buffer
	command.Stdout, command.Stderr = &stdout, &stderr
	if err := command.Run(); err != nil {
		name := args[0]
		if len(args) > 1 && !strings.HasPrefix(args[1], "-") {
			name += " " + args[1]
		}
		return stdout.Bytes(), &commandError{program: filepath.Base(program), command: name, err: err, stderr: strings.TrimSpace(stderr.String())}
	}
	return stdout.Bytes(), nil
}
