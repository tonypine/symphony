package docker

import (
	"context"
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
	defer func() { _, _ = run(context.Background(), nil, nil, "rm", "-f", container) }()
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
}

// Launch starts the adapter with `docker exec -i` as the sandbox's user, in a session of its own
// whose id it writes to a file, so it and everything it starts (a browser) can be ended together.
func (l adapterLauncher) Launch(ctx context.Context, folder string, session uisession.Request) (uisession.Process, error) {
	relative, err := filepath.Rel(l.root, folder)
	if err != nil || strings.HasPrefix(relative, "..") || strings.Contains(relative, "/") {
		return nil, fmt.Errorf("%s is not an adapter in the cache", folder)
	}
	pidFile := "/tmp/symphony-ui-session-" + strconv.FormatInt(time.Now().UnixNano(), 36) + ".pid"
	executable := adaptersDir + "/" + relative + "/bin/adapter"
	command := exec.Command("docker", "exec", "-i", "-u", sandboxUser, "-w", adaptersDir+"/"+relative, l.container,
		"setsid", "sh", "-c", adapterScript, "adapter", pidFile, session.EvidenceDir, executable)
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
	process := &adapterProcess{command: command, stdin: stdin, stdout: stdout.Reader(), stderr: stderr, container: l.container, pidFile: pidFile, done: make(chan struct{}), inEmulator: strings.HasPrefix(session.Adapter, "android-")}
	go func() {
		process.waitErr = command.Wait()
		stdout.Ended()
		close(process.done)
	}()
	return process, nil
}

// adapterScript writes its session's id, then runs the adapter ($3) with only the allow-listed part
// of the sandbox's environment, as SymphonyElixir.UiDriver.Adapter starts one: PATH, HOME, TMPDIR,
// LANG and LC_*, and UI_EVIDENCE_DIR ($2). The container's own (its proxy, a run's credentials
// passed to the runner) never reaches it.
const adapterScript = `echo $$ > "$1"; evidence="$2" executable="$3"; set --; ` +
	`for name in PATH HOME TMPDIR LANG $(env | sed -n 's/^\(LC_[A-Za-z0-9_]*\)=.*/\1/p'); do ` +
	`eval "[ -n \"\${$name+set}\" ] && set -- \"\$@\" \"$name=\$$name\""; done; ` +
	`exec env -i "$@" UI_EVIDENCE_DIR="$evidence" "$executable"`

// stderrDrainGrace is how long an adapter's stderr is read past its end.
const stderrDrainGrace = time.Second

// adapterProcess is an adapter running in a container through `docker exec -i`.
type adapterProcess struct {
	command   *exec.Cmd
	stdin     io.WriteCloser
	stdout    io.Reader
	stderr    *uisession.Tail
	container string
	pidFile   string
	done      chan struct{}
	waitErr   error
	// inEmulator: the adapter's app runs in the sandbox's Android emulator, which stays warm past the
	// session, where Stop ends nothing.
	inEmulator bool
}

// AwaitPassEnd says what Stop does not see.
func (p *adapterProcess) AwaitPassEnd(context.Context) (unchecked string, err error) {
	if p.inEmulator {
		return "its app runs in the sandbox's Android emulator, which stays, and the host does not look inside it", nil
	}
	return "", nil
}

func (p *adapterProcess) Stdin() io.WriteCloser { return p.stdin }
func (p *adapterProcess) Stdout() io.Reader     { return p.stdout }
func (p *adapterProcess) Wait() error           { <-p.done; return p.waitErr }
func (p *adapterProcess) Stderr() string        { return p.stderr.String() }

// Stop closes the adapter's stdin, which ends a protocol session, and waits a moment; then kills
// its whole session in the container (killing the docker client alone would leave it running), and
// answers each process of it that still runs.
func (p *adapterProcess) Stop() error {
	_ = p.stdin.Close()
	select {
	case <-p.done:
	case <-time.After(stopGrace):
	}
	ctx, cancel := context.WithTimeout(context.Background(), controlTimeout)
	defer cancel()
	left, err := run(ctx, nil, nil, "exec", p.container, "sh", "-c", endSessionScript, "stop", p.pidFile)
	if p.command.Process != nil {
		_ = p.command.Process.Kill()
	}
	<-p.done
	if err != nil {
		return fmt.Errorf("ending the adapter's processes in %s: %w", p.container, err)
	}
	if still := strings.TrimSpace(string(left)); still != "" {
		return fmt.Errorf("processes of the adapter still run in %s after SIGKILL: %s", p.container, strings.Join(strings.Fields(still), " "))
	}
	return nil
}

// endSessionScript kills every process of the session whose id the file $1 holds, waits up to 5 s for
// them to go, and prints those that did not: the file is kept for them, so they are looked for again.
// A zombie runs nothing and is left out.
const endSessionScript = `[ -s "$1" ] || exit 0; session=$(cat "$1"); ` +
	`left() { ps -o stat=,pid=,args= -s "$session" | grep -v '^Z'; }; ` +
	`pkill -KILL -s "$session"; tries=0; ` +
	`while [ -n "$(left)" ] && [ $tries -lt 25 ]; do sleep 0.2; tries=$((tries + 1)); done; left || rm -f "$1"`

// serveAgentSocket has the ticket's agent socket answer UI sessions, app services and runtime
// fills (with the spec's image, as Create's fill), once; the services are held to the spec's
// limits, the sandbox's, and to the images the spec names, which each of the ticket's runs sets
// again. The limits are taken once per ticket, at its first
// Create: a later spec with other limits has Create restore those, but the services are still cut
// from the first. A ticket's host and slot do not change between its runs; passing the limits with
// each start would need the services request to carry them.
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
	if _, serving := d.agentServers[ticket]; serving {
		return nil
	}
	image, limits := spec.Image, spec.Limits
	server := &uisession.Server{
		Fetcher:  d.fetcher(),
		Launcher: adapterLauncher{root: d.AdapterRoot, container: containerName(ticket)},
		Services: appServices{ticket: ticket, limits: limits, images: images},
		Runtimes: runtimeFiller{driver: d, image: image},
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
	}
}

func (d *Driver) fetcher() *adapterFetcher {
	if d.adapterFetcher == nil {
		d.adapterFetcher = &adapterFetcher{root: d.AdapterRoot}
	}
	return d.adapterFetcher
}
