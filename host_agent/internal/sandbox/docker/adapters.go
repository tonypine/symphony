package docker

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/capacity"
	"github.com/tonypine/symphony/host_agent/internal/heavy"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

// The UI adapters of a Linux host (uisession). An adapter's artifact is the image
// ghcr.io/tonypine/symphony-ui-adapter-<adapter>:<tree>, its folder at /adapter
// (scripts/build-adapter.sh). The agent copies the folder once per tree into AdapterRoot, which
// every sandbox mounts read-only at /opt/symphony/adapters, and runs the adapter in the ticket's
// container as the sandbox's user with `docker exec -i`. The runner asks for it on the sandbox's
// agent socket, /run/symphony/agent.sock, beside its control socket.
const (
	adapterRepository = "ghcr.io/tonypine/symphony-ui-adapter-"
	adaptersDir       = "/opt/symphony/adapters"
	agentSocket       = "agent.sock"
	// sandboxUser is the run image's user, which the runner runs as.
	sandboxUser = "runner"
	// stopGrace is how long an adapter whose stdin closed has to end before it is killed.
	stopGrace = 5 * time.Second
)

// CapabilityNode is the Node major the run image carries (images/run/Dockerfile, NODE_VERSION):
// the runtime of the adapters that need node.
const CapabilityNode = "24"

// runImageNodeInstalls is where the run image's mise keeps its Node (images/run/Dockerfile:
// MISE_DATA_DIR=/opt/mise, `mise use --global "node@${NODE_VERSION}"`).
const runImageNodeInstalls = "/opt/mise/installs/node"

// nodeBinScript prints the bin folder of the run image's Node of major $1, found by path under the
// image's mise installs (${MISE_DATA_DIR:-/opt/mise}/installs/node: the full version, 24.x.y, with
// maybe 24 or 24.x links to it), a real folder before a link; it prints nothing and fails when
// there is none. It never asks mise, whose shim resolves node from the sandbox's mise config (a
// repository's runtimes, the host's runtime cache) and may name a version no one installed.
const nodeBinScript = `major="$1"; installs="${MISE_DATA_DIR:-/opt/mise}/installs/node"; link=""; ` +
	`for folder in "$installs/$major" "$installs/$major".*; do [ -x "$folder/bin/node" ] || continue; ` +
	`if [ -L "$folder" ]; then [ -n "$link" ] || link="$folder/bin"; else echo "$folder/bin"; exit 0; fi; done; ` +
	`[ -n "$link" ] && { echo "$link"; exit 0; }; exit 1`

// Capabilities are what a Linux host's sandboxes offer a run beyond the host's kind: the run
// image's Node, for the adapters that require it (capabilities.json, requires), and the run image's
// Android emulator on KVM when the host's KVM device opens (every sandbox is given it: kvmArgs).
func (d *Driver) Capabilities() map[string]string {
	offered := map[string]string{"node": CapabilityNode}
	if emulator := d.androidEmulator(); emulator != "" {
		offered[capacity.CapabilityAndroidEmulator] = emulator
	}
	return offered
}

func (d *Driver) androidEmulator() string {
	offer, reason := d.kvmOffer()
	d.noteAndroidEmulator(reason)
	return offer
}

// ImageArchesWithEmulator are the architectures whose run image carries the Android emulator
// (images/run/Dockerfile installs it on amd64; on arm64 only when sdkmanager has one, which is not
// verified, so an arm64 host never offers it).
var ImageArchesWithEmulator = map[string]bool{"amd64": true}

// kvmOffer is the android-emulator a sandbox can really use, with why not when it is none: the
// run image of the host's architecture carries the emulator, and the sandbox's user (the image's
// runner, given the device's group with --group-add) can open the KVM device: it is read-write for
// everyone, or for its group, whose id the agent reads.
func (d *Driver) kvmOffer() (string, string) {
	arch := d.Arch
	if arch == "" {
		arch = runtime.GOARCH
	}
	if !ImageArchesWithEmulator[arch] {
		return "", fmt.Sprintf("android-emulator not offered: the %s run image carries no Android emulator", arch)
	}
	if (capacity.AndroidEmulatorProbe{KVMDevice: d.KVMDevice}).Offer("linux") == "" {
		return "", fmt.Sprintf("android-emulator not offered: %s does not open", d.KVMDevice)
	}
	info, err := os.Stat(d.KVMDevice)
	if err != nil {
		return "", fmt.Sprintf("android-emulator not offered: %v", err)
	}
	mode := info.Mode().Perm()
	if mode&0o006 == 0o006 {
		return capacity.AndroidEmulatorKVM, ""
	}
	if _, ok := fileGroup(info); ok && mode&0o060 == 0o060 {
		return capacity.AndroidEmulatorKVM, ""
	}
	return "", fmt.Sprintf("android-emulator not offered: %s is %#o, which the sandbox's user cannot open (make it group or world read-write)", d.KVMDevice, mode)
}

// noteAndroidEmulator logs why the host offers no Android emulator, once each time the reason changes.
func (d *Driver) noteAndroidEmulator(reason string) {
	d.agentMu.Lock()
	defer d.agentMu.Unlock()
	if reason == d.androidReason {
		return
	}
	d.androidReason = reason
	if reason != "" && d.Log != nil {
		d.Log.Print(reason)
	}
}

// kvmArgs give a sandbox the host's KVM device, and its group, so the run image's user opens it:
// none on a host whose sandboxes could not use it.
func (d *Driver) kvmArgs() []string {
	if d.androidEmulator() == "" {
		return nil
	}
	info, err := os.Stat(d.KVMDevice)
	if err != nil {
		return nil
	}
	args := []string{"--device", d.KVMDevice}
	if group, ok := fileGroup(info); ok {
		args = append(args, "--group-add", strconv.FormatUint(uint64(group), 10))
	}
	return args
}

// adapterFetcher copies an adapter's folder out of its artifact into the cache, once per tree.
type adapterFetcher struct {
	root string
	mu   sync.Mutex
}

// Fetch answers the adapter's folder in the cache, copying it from its artifact when it is not there.
func (f *adapterFetcher) Fetch(ctx context.Context, adapter, tree string) (string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	name := adapter + "-" + tree
	folder := filepath.Join(f.root, name)
	if _, err := os.Stat(filepath.Join(folder, "bin", "adapter")); err == nil {
		return folder, nil
	}
	if err := os.MkdirAll(f.root, 0o755); err != nil {
		return "", err
	}
	partial := folder + ".partial"
	if err := os.RemoveAll(partial); err != nil {
		return "", err
	}
	// The artifact's image has no command: one is named so a container can be made from it.
	created, err := run(ctx, nil, nil, "create", adapterRepository+adapter+":"+tree, "adapter")
	if err != nil {
		return "", fmt.Errorf("fetching the artifact: %w", err)
	}
	container := strings.TrimSpace(string(created))
	defer func() { _, _ = run(context.Background(), nil, nil, "rm", "-f", "-v", container) }()
	if _, err := run(ctx, nil, nil, "cp", container+":/adapter", partial); err != nil {
		return "", fmt.Errorf("copying the adapter out of its artifact: %w", err)
	}
	if _, err := os.Stat(filepath.Join(partial, "bin", "adapter")); err != nil {
		os.RemoveAll(partial)
		return "", errors.New("the artifact holds no bin/adapter")
	}
	if err := os.Rename(partial, folder); err != nil {
		return "", err
	}
	return folder, nil
}

// adapterLauncher runs an adapter from the cache in one ticket's container.
type adapterLauncher struct {
	root      string
	container string
	// started is told a session's adapter runs.
	started func()
}

// Launch starts the adapter with `docker exec -i` as the sandbox's user, marked (uisession.SessionMark),
// so it and everything it starts (a browser, which puts itself in a session of its own) can be ended
// together. setsid waits for the adapter (-w): runc starts an exec's process as a session leader, so
// setsid forks, and without -w its parent exited at once with status 0, ending the exec; Docker then
// closed the exec's streams, the adapter's stdin with them, two seconds later, and the adapter ended
// after its first commands.
func (l adapterLauncher) Launch(ctx context.Context, folder string, session uisession.Request) (uisession.Process, error) {
	relative, err := filepath.Rel(l.root, folder)
	if err != nil || strings.HasPrefix(relative, "..") || strings.Contains(relative, "/") {
		return nil, fmt.Errorf("%s is not an adapter in the cache", folder)
	}
	node, err := l.node(ctx, session.Adapter)
	if err != nil {
		return nil, err
	}
	mark := uisession.NewSessionMark()
	executable := adaptersDir + "/" + relative + "/bin/adapter"
	command := exec.Command("docker", "exec", "-i", "-u", sandboxUser, "-w", adaptersDir+"/"+relative, l.container,
		"setsid", "-w", "sh", "-c", adapterScript, "adapter", node, mark, session.EvidenceDir, executable)
	stdout, err := uisession.NewAdapterOutput(command)
	if err != nil {
		return nil, err
	}
	stdin, err := command.StdinPipe()
	if err != nil {
		stdout.Started(err)
		return nil, err
	}
	stderr := &uisession.Tail{}
	command.Stderr = stderr
	// A process the adapter started may keep its stderr open past its end: Wait reads it that long
	// at most.
	command.WaitDelay = stderrDrainGrace
	err = command.Start()
	stdout.Started(err)
	if err != nil {
		return nil, err
	}
	process := &adapterProcess{command: command, stdin: stdin, stdout: stdout.Reader(), stderr: stderr, container: l.container, mark: mark, node: node, done: make(chan struct{}), inEmulator: strings.HasPrefix(session.Adapter, "android-")}
	if _, err := os.Stat(filepath.Join(folder, "bin", "end-app")); err == nil {
		process.endApp, process.target = filepath.Join(filepath.Dir(executable), "end-app"), string(session.Target)
	}
	go func() {
		process.waitErr = command.Wait()
		stdout.Ended()
		close(process.done)
	}()
	if l.started != nil {
		l.started()
	}
	return process, nil
}

// node is the bin folder of the run image's Node, which the adapter runs on (nodeBinScript), or an
// error naming the missing runtime: the session then fails before any adapter starts, as a host's.
func (l adapterLauncher) node(ctx context.Context, adapter string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, controlTimeout)
	defer cancel()
	out, err := run(ctx, nil, nil, "exec", "-u", sandboxUser, l.container, "sh", "-c", nodeBinScript, "node-bin", CapabilityNode)
	if folder := strings.TrimSpace(string(out)); err == nil && folder != "" {
		return folder, nil
	}
	missing := fmt.Sprintf("the run image has no Node %s for the adapter %s (looked under %s)", CapabilityNode, adapter, runImageNodeInstalls)
	var failed *commandError
	if errors.As(err, &failed) && failed.stderr != "" {
		missing += ": " + failed.stderr
	}
	return "", errors.New(missing)
}

// adapterScript runs the adapter ($4) with only the allow-listed part of the sandbox's environment, as
// SymphonyElixir.UiDriver.Adapter starts one: PATH, HOME, TMPDIR, LANG and LC_*, with UI_EVIDENCE_DIR ($3)
// and its session's mark ($2). The container's own (its proxy, a run's credentials passed to the runner)
// never reaches it. The run image's Node ($1, a bin folder) comes first on its PATH, so the adapter's
// `node` is that one and never mise's shim.
const adapterScript = `node="$1" mark="$2" evidence="$3" executable="$4"; set --; ` + nodeFirst + keepEnvironment +
	`exec env -i "$@" ` + uisession.SessionMark + `="$mark" UI_EVIDENCE_DIR="$evidence" "$executable"`

// nodeFirst puts the Node bin folder $node first on PATH.
const nodeFirst = `PATH="$node${PATH:+:$PATH}"; `

// keepEnvironment makes the arguments the allow-listed variables that are set, as NAME=value.
const keepEnvironment = `for name in PATH HOME TMPDIR LANG $(env | sed -n 's/^\(LC_[A-Za-z0-9_]*\)=.*/\1/p'); do ` +
	`eval "[ -n \"\${$name+set}\" ] && set -- \"\$@\" \"$name=\$$name\""; done; `

// endAppScript runs an adapter's bin/end-app ($2) on its session's target ($3) with the environment the
// adapter had, the run image's Node ($1) first on its PATH.
const endAppScript = `node="$1" executable="$2" target="$3"; set --; ` + nodeFirst + keepEnvironment + `exec env -i "$@" "$executable" "$target"`

// stderrDrainGrace is how long an adapter's stderr is read past its end.
const stderrDrainGrace = time.Second

// adapterProcess is an adapter running in a container through `docker exec -i`.
type adapterProcess struct {
	command   *exec.Cmd
	stdin     io.WriteCloser
	stdout    io.Reader
	stderr    *uisession.Tail
	container string
	mark      string
	// node is the bin folder of the run image's Node the adapter runs on.
	node    string
	done    chan struct{}
	waitErr error
	// inEmulator: the adapter's app runs in the sandbox's Android emulator, which stays warm past the
	// session, where Stop ends nothing. endApp is the adapter's bin/end-app in the container, "" when it
	// has none, and target the session's, which names the app.
	inEmulator bool
	endApp     string
	target     string
}

// PassHold is the app the adapter's session drove, in the sandbox's emulator.
func (p *adapterProcess) PassHold() string {
	if !p.inEmulator && p.endApp == "" {
		return "the adapter's processes"
	}
	return "the app in the sandbox's Android emulator (" + p.target + ")"
}

// AwaitPassEnd has an adapter whose app runs apart from it, in the sandbox's Android emulator, which
// stays, end that app and ask the device whether it is gone (its bin/end-app: adapters/README.md). It is
// unchecked when the device does not answer, and for an adapter that does not ask it.
func (p *adapterProcess) AwaitPassEnd(ctx context.Context) (unchecked string, err error) {
	if p.endApp == "" {
		if p.inEmulator {
			return "its adapter has no bin/end-app, so the Android device was not asked whether the app is gone", nil
		}
		return "", nil
	}
	ctx, cancel := context.WithTimeout(ctx, endAppWithin)
	defer cancel()
	answer, err := run(ctx, nil, nil, "exec", "-u", sandboxUser, p.container, "sh", "-c", endAppScript, "end-app", p.node, p.endApp, p.target)
	if isMissing(err) {
		// The sandbox is removed, the emulator with it.
		return "", nil
	}
	var ended struct {
		Closed bool   `json:"closed"`
		Detail string `json:"detail"`
	}
	if err == nil {
		err = json.Unmarshal(answer, &ended)
	}
	if err != nil {
		return "the Android device did not say whether the app is gone: " + err.Error(), nil
	}
	if !ended.Closed {
		return "", errors.New("in the sandbox's Android emulator, " + ended.Detail)
	}
	return "", nil
}

// endAppWithin bounds an adapter's bin/end-app, whose own questions to the device are shorter.
const endAppWithin = 25 * time.Second

func (p *adapterProcess) Stdin() io.WriteCloser { return p.stdin }
func (p *adapterProcess) Stdout() io.Reader     { return p.stdout }
func (p *adapterProcess) Wait() error           { <-p.done; return p.waitErr }
func (p *adapterProcess) Stderr() string        { return p.stderr.String() }

// Stop closes the adapter's stdin, which ends a protocol session, and waits a moment; then kills
// its whole session in the container (killing the docker client alone would leave it running), and
// answers each process of it that still runs, else why that is not known (uisession.NotChecked).
func (p *adapterProcess) Stop() error {
	_ = p.stdin.Close()
	select {
	case <-p.done:
	case <-time.After(stopGrace):
	}
	ctx, cancel := context.WithTimeout(context.Background(), controlTimeout)
	defer cancel()
	left, err := run(ctx, nil, nil, "exec", "-u", sandboxUser, p.container, "sh", "-c", endSessionScript, "stop", uisession.SessionMark+"="+p.mark)
	if p.command.Process != nil {
		_ = p.command.Process.Kill()
	}
	<-p.done
	if isMissing(err) {
		// The sandbox is removed, and everything in it.
		return nil
	}
	if err != nil {
		return uisession.NotChecked{Why: fmt.Sprintf("ending the adapter's processes in %s: %v", p.container, err)}
	}
	var still, unread []string
	for _, line := range strings.Split(string(left), "\n") {
		words := strings.Join(strings.Fields(line), " ")
		if hidden, found := strings.CutPrefix(words, "unread "); found {
			unread = append(unread, hidden)
		} else if words != "" {
			still = append(still, words)
		}
	}
	if len(still) > 0 {
		return fmt.Errorf("processes of the adapter still run in %s after SIGKILL: %s", p.container, strings.Join(still, " "))
	}
	if len(unread) > 0 {
		return uisession.NotChecked{Why: fmt.Sprintf("the environment of %s in %s cannot be read, so whether the pass started it is not known", strings.Join(unread, ", "), p.container)}
	}
	return nil
}

// endSessionScript kills every process that carries the mark $1 in its environment, and those started by one
// whose own environment cannot be read (a browser's sandboxed processes), waits up to 5 s for them to go, and
// prints those that did not. Run again it finds them again. A child whose environment reads without the mark
// was started to outlive the session (an emulator) and is left. One of the user's whose environment cannot be
// read and whose parent ended is printed after "unread": nothing tells whose it is. It runs as the sandbox's user, whose
// processes it reads. A zombie runs nothing and is left out.
const endSessionScript = `mark="$1"; found=" "; ` +
	`has() { case "$found" in *" $1 "*) return 0 ;; esac; return 1; }; ` +
	`add() { has "$1" || found="$found$1 "; }; ` +
	`look() { more=" "; for folder in /proc/[0-9]*; do pid="${folder#/proc/}"; ` +
	`if environment=$(tr '\0' '\n' 2>/dev/null < "$folder/environ"); then ` +
	`if printf '%s\n' "$environment" | grep -qxF "$mark"; then add "$pid"; fi; else more="$more$pid "; fi; done 2>/dev/null; ` +
	`again=1; while [ "$again" = 1 ]; do again=0; for pid in $more; do ` +
	`parent=$(ps -o ppid= -p "$pid" | tr -d ' '); if [ -n "$parent" ] && has "$parent" && ! has "$pid"; then add "$pid"; again=1; fi; done; done; }; ` +
	`left() { for pid in $found; do ps -o stat=,pid=,args= -p "$pid" | grep -v '^Z'; done; }; ` +
	`unread() { for pid in $more; do has "$pid" || ps -o ppid=,uid=,stat=,pid=,args= -p "$pid"; done | ` +
	`while read -r parent user state rest; do case "$state" in Z*) continue ;; esac; ` +
	`[ "$parent" = 1 ] && [ "$user" = "$(id -u)" ] && echo "unread $rest"; done; }; ` +
	`tries=0; while :; do look; still=$(left); [ -n "$still" ] || { unread; exit 0; }; ` +
	`[ $tries -lt 25 ] || { echo "$still"; exit 0; }; ` +
	`kill -KILL $found 2>/dev/null; sleep 0.2; tries=$((tries + 1)); done`

// serveAgentSocket has the ticket's agent socket answer UI sessions, app services and runtime
// fills (with the spec's image, as Create's fill), once; the services are held to the spec's
// limits, the sandbox's, and to the images the spec names, which each of the ticket's runs sets
// again.
func (d *Driver) serveAgentSocket(ticket string, spec sandbox.Spec) error {
	d.agentMu.Lock()
	defer d.agentMu.Unlock()
	if d.agentServers == nil {
		d.agentServers = map[string]*uisession.Server{}
		d.serviceImages = map[string]*serviceImages{}
	}
	images, known := d.serviceImages[ticket]
	if !known {
		images = &serviceImages{}
		d.serviceImages[ticket] = images
	}
	images.set(spec.AppServiceImages)
	if d.limits == nil {
		d.limits = map[string]sandbox.Limits{}
	}
	d.limits[ticket] = spec.Limits
	if _, serving := d.agentServers[ticket]; serving {
		return nil
	}
	image := spec.Image
	server := &uisession.Server{
		Fetcher:  d.fetcher(),
		Launcher: adapterLauncher{root: d.AdapterRoot, container: containerName(ticket), started: func() { d.watchRunner(ticket) }},
		Services: ticketServices{driver: d, ticket: ticket},
		Runtimes: runtimeFiller{driver: d, image: image},
		Heavy:    heavy.Handler(&d.heavySteps, ticket),
		Memory:   d.serveMemory(ticket),
		Log:      d.Log,
	}
	if err := server.Listen(filepath.Join(d.ControlRoot, ticket, agentSocket)); err != nil {
		return fmt.Errorf("the agent socket: %w", err)
	}
	d.agentServers[ticket] = server
	return nil
}

// closeAgentSocket stops the ticket's agent socket; its open sessions end with their container.
func (d *Driver) closeAgentSocket(ticket string) {
	d.agentMu.Lock()
	defer d.agentMu.Unlock()
	if server, serving := d.agentServers[ticket]; serving {
		_ = server.Close()
		delete(d.agentServers, ticket)
		delete(d.serviceImages, ticket)
		delete(d.limits, ticket)
		delete(d.memoryKills, ticket)
		delete(d.memoryStops, ticket)
		delete(d.containerIDs, ticket)
		delete(d.ownMemory, ticket)
	}
}

func (d *Driver) fetcher() *adapterFetcher {
	if d.adapterFetcher == nil {
		d.adapterFetcher = &adapterFetcher{root: d.AdapterRoot}
	}
	return d.adapterFetcher
}

// HasAdapter says the folder of adapter at tree is in the host's adapter cache (sandbox.AdapterFetcher).
func (d *Driver) HasAdapter(adapter, tree string) bool {
	_, err := os.Stat(filepath.Join(d.AdapterRoot, adapter+"-"+tree, "bin", "adapter"))
	return err == nil
}

// FetchAdapter copies the folder of adapter at tree out of its artifact into the host's adapter
// cache, as a UI session's start does (sandbox.AdapterFetcher): a run's commands use its browser.
func (d *Driver) FetchAdapter(ctx context.Context, adapter, tree, _ string) error {
	_, err := d.fetcher().Fetch(ctx, adapter, tree)
	return err
}
