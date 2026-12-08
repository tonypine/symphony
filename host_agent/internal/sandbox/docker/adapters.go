package docker

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/capacity"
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
	return capacity.AndroidEmulatorProbe{KVMDevice: d.KVMDevice}.Offer("linux")
}

// kvmArgs give a sandbox the host's KVM device, and its group, so the run image's user opens it:
// none on a host without KVM.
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
	stdin, err := command.StdinPipe()
	if err != nil {
		return nil, err
	}
	stdout, err := command.StdoutPipe()
	if err != nil {
		return nil, err
	}
	if err := command.Start(); err != nil {
		return nil, err
	}
	process := &adapterProcess{command: command, stdin: stdin, stdout: stdout, container: l.container, pidFile: pidFile, done: make(chan struct{})}
	go func() {
		process.waitErr = command.Wait()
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

// adapterProcess is an adapter running in a container through `docker exec -i`.
type adapterProcess struct {
	command   *exec.Cmd
	stdin     io.WriteCloser
	stdout    io.Reader
	container string
	pidFile   string
	done      chan struct{}
	waitErr   error
}

func (p *adapterProcess) Stdin() io.WriteCloser { return p.stdin }
func (p *adapterProcess) Stdout() io.Reader     { return p.stdout }
func (p *adapterProcess) Wait() error           { <-p.done; return p.waitErr }

// Stop closes the adapter's stdin, which ends a protocol session, and waits a moment; then kills
// its whole session in the container (killing the docker client alone would leave it running).
func (p *adapterProcess) Stop() error {
	_ = p.stdin.Close()
	select {
	case <-p.done:
	case <-time.After(stopGrace):
	}
	ctx, cancel := context.WithTimeout(context.Background(), controlTimeout)
	defer cancel()
	kill := `[ -f "$1" ] && kill -KILL -- "-$(cat "$1")" 2>/dev/null; rm -f "$1"`
	_, _ = run(ctx, nil, nil, "exec", p.container, "sh", "-c", kill, "stop", p.pidFile)
	if p.command.Process != nil {
		_ = p.command.Process.Kill()
	}
	<-p.done
	return nil
}

// serveAgentSocket has the ticket's agent socket answer UI sessions, once.
func (d *Driver) serveAgentSocket(ticket string) error {
	d.agentMu.Lock()
	defer d.agentMu.Unlock()
	if d.agentServers == nil {
		d.agentServers = map[string]*uisession.Server{}
	}
	if _, serving := d.agentServers[ticket]; serving {
		return nil
	}
	server := &uisession.Server{
		Fetcher:  d.fetcher(),
		Launcher: adapterLauncher{root: d.AdapterRoot, container: containerName(ticket)},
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
	}
}

func (d *Driver) fetcher() *adapterFetcher {
	if d.adapterFetcher == nil {
		d.adapterFetcher = &adapterFetcher{root: d.AdapterRoot}
	}
	return d.adapterFetcher
}
