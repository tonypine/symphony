// Package docker is the Linux host's sandbox driver: a ticket's sandbox is a container,
// symphony-sbx-<ticket>, from the run image, with the run's CPU and memory limits, its own volume
// for /work (the ticket's workspace) and its own internal network, whose only way out is the
// host agent's egress proxy on the network's gateway (HTTPS_PROXY). The repository's caches are
// host folders, one per lockfile hash, mounted at /cache/<hash>; the runner's control socket is in
// a host folder per ticket, mounted at /run/symphony.
//
// The container's own process only keeps it up; each run's runner is started in it with
// `docker exec -d -e NAME …`, the values in the docker client's environment, so a credential is
// never in the container's config, on a command line or on disk.
package docker

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/egress"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// Driver makes the sandboxes as containers through the machine's docker CLI.
type Driver struct {
	Proxy *egress.Proxy
	// ControlRoot holds a folder per ticket with the runner's control socket in it.
	ControlRoot string
	// CacheRoot holds a folder per lockfile hash.
	CacheRoot string
	// ProxyPort is the egress proxy's port on each sandbox network's gateway.
	ProxyPort int
	// Runner is the runner's command in the run image.
	Runner string
}

// The sandbox's side of its mounts.
const (
	workDir        = "/work"
	controlDir     = "/run/symphony"
	controlSocket  = "control.sock"
	cacheDir       = "/cache"
	controlTimeout = 10 * time.Second
)

// New is the driver with the host's folders: /run/symphony, /var/cache/symphony, the proxy on 3128.
func New(proxy *egress.Proxy) *Driver {
	return &Driver{
		Proxy:       proxy,
		ControlRoot: "/run/symphony",
		CacheRoot:   "/var/cache/symphony",
		ProxyPort:   3128,
		Runner:      "symphony_runner",
	}
}

var _ sandbox.Driver = (*Driver)(nil)

func containerName(ticket string) string { return "symphony-sbx-" + ticket }
func networkName(ticket string) string   { return containerName(ticket) + "-net" }
func volumeName(ticket string) string    { return containerName(ticket) + "-work" }

// Create makes the ticket's container, its volume and its network, or finds them; starts the
// container when it is not running, and sets its egress to spec's allowlist.
func (d *Driver) Create(ctx context.Context, spec sandbox.Spec) (sandbox.Sandbox, error) {
	ticket := spec.TicketKey()
	if err := sandbox.CheckName(ticket); err != nil {
		return sandbox.Sandbox{}, err
	}
	box := sandbox.Sandbox{Ticket: ticket}
	container, err := d.inspect(ctx, ticket)
	if err != nil {
		return box, err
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
		if _, err := run(ctx, nil, nil, "start", containerName(ticket)); err != nil {
			return box, err
		}
		if container, err = d.inspect(ctx, ticket); err != nil {
			return box, err
		}
		if container == nil {
			return box, fmt.Errorf("container %s is gone", containerName(ticket))
		}
	}
	address := container.address(networkName(ticket))
	if address == "" {
		return box, fmt.Errorf("container %s has no address on %s", containerName(ticket), networkName(ticket))
	}
	d.Proxy.Allow(address, spec.Allowlist())
	return box, nil
}

// listen makes the ticket's network when asked to, and has the proxy listen on its gateway.
func (d *Driver) listen(ctx context.Context, ticket string, makeNetwork bool) (string, error) {
	network := networkName(ticket)
	gateway, err := d.gateway(ctx, network)
	if err != nil {
		return "", err
	}
	if gateway == "" && makeNetwork {
		if _, err := run(ctx, nil, nil, "network", "create", "--internal", "--label", "symphony.ticket="+ticket, network); err != nil {
			return "", err
		}
		if gateway, err = d.gateway(ctx, network); err != nil {
			return "", err
		}
	}
	if gateway == "" {
		return "", fmt.Errorf("network %s has no gateway", network)
	}
	return d.Proxy.Listen(net.JoinHostPort(gateway, strconv.Itoa(d.ProxyPort)))
}

func (d *Driver) create(ctx context.Context, spec sandbox.Spec, proxyAddress string) error {
	ticket := spec.TicketKey()
	if _, err := run(ctx, nil, nil, "volume", "create", "--label", "symphony.ticket="+ticket, volumeName(ticket)); err != nil {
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
		"--cpus", strconv.FormatFloat(spec.Limits.CPUs, 'f', -1, 64),
		"--memory", strconv.Itoa(spec.Limits.MemoryMB) + "m",
		"--network", networkName(ticket),
		"--mount", "type=volume,src=" + volumeName(ticket) + ",dst=" + workDir,
		"--mount", "type=bind,src=" + control + ",dst=" + controlDir,
	}
	for _, hash := range spec.Caches {
		cache := filepath.Join(d.CacheRoot, hash)
		if err := sharedDir(d.CacheRoot, cache); err != nil {
			return err
		}
		args = append(args, "--mount", "type=bind,src="+cache+",dst="+cacheDir+"/"+hash)
	}
	args = append(args,
		"-e", "HTTPS_PROXY="+proxy, "-e", "https_proxy="+proxy,
		"-e", "HTTP_PROXY="+proxy, "-e", "http_proxy="+proxy,
		"--workdir", workDir, "--entrypoint", "sleep", spec.Image, "infinity")
	_, err := run(ctx, nil, nil, args...)
	return err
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
// the runner on it in the background with start.Env.
func (d *Driver) StartRunner(ctx context.Context, box sandbox.Sandbox, start sandbox.RunStart) error {
	if err := sandbox.CheckName(box.Ticket); err != nil {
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
	container := containerName(box.Ticket)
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
	args = append(args, container, d.Runner, "start", "--spec", specPath, "--control", controlDir+"/"+controlSocket)
	if _, err := run(ctx, env, nil, args...); err != nil {
		return fmt.Errorf("starting the runner: %w", err)
	}
	return nil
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
	if err := sandbox.CheckName(box.Ticket); err != nil {
		return err
	}
	connection, err := d.dialControl(ctx, box.Ticket)
	if err != nil {
		return err
	}
	return write(connection, message)
}

func (d *Driver) dialControl(ctx context.Context, ticket string) (net.Conn, error) {
	ctx, cancel := context.WithTimeout(ctx, controlTimeout)
	defer cancel()
	var dialer net.Dialer
	return dialer.DialContext(ctx, "unix", filepath.Join(d.ControlRoot, ticket, controlSocket))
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
	if err := sandbox.CheckName(box.Ticket); err != nil {
		return err
	}
	connection, err := d.dialControl(ctx, box.Ticket)
	if err != nil {
		return nil
	}
	return write(connection, sandbox.ControlMessage{Type: sandbox.ControlStop})
}

// Remove tells the runner to cancel, then deletes the container, its network, its volume and its
// control folder, and takes its egress away. The caches stay: other tickets share them.
func (d *Driver) Remove(ctx context.Context, box sandbox.Sandbox) error {
	ticket := box.Ticket
	if err := sandbox.CheckName(ticket); err != nil {
		return err
	}
	if connection, err := d.dialControl(ctx, ticket); err == nil {
		_ = write(connection, sandbox.ControlMessage{Type: sandbox.ControlCancel})
	}
	container, err := d.inspect(ctx, ticket)
	if err != nil {
		return err
	}
	if container != nil {
		if address := container.address(networkName(ticket)); address != "" {
			d.Proxy.Forget(address)
		}
	}
	for _, args := range [][]string{
		{"rm", "-f", containerName(ticket)},
		{"network", "rm", networkName(ticket)},
		{"volume", "rm", volumeName(ticket)},
	} {
		if _, err := run(ctx, nil, nil, args...); err != nil && !isMissing(err) {
			return err
		}
	}
	return os.RemoveAll(filepath.Join(d.ControlRoot, ticket))
}

// Health is missing without a container, stopped when it does not run, running when a runner
// listens on its control socket, else idle.
func (d *Driver) Health(ctx context.Context, box sandbox.Sandbox) (sandbox.State, error) {
	if err := sandbox.CheckName(box.Ticket); err != nil {
		return "", err
	}
	container, err := d.inspect(ctx, box.Ticket)
	if err != nil {
		return "", err
	}
	switch {
	case container == nil:
		return sandbox.StateMissing, nil
	case container.State.Status != "running":
		return sandbox.StateStopped, nil
	}
	connection, err := d.dialControl(ctx, box.Ticket)
	if err != nil {
		return sandbox.StateIdle, nil
	}
	connection.Close()
	return sandbox.StateRunning, nil
}

type containerState struct {
	State struct {
		Status string `json:"Status"`
	} `json:"State"`
	NetworkSettings struct {
		Networks map[string]struct {
			IPAddress string `json:"IPAddress"`
		} `json:"Networks"`
	} `json:"NetworkSettings"`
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

// gateway is the network's gateway address, "" when there is no such network.
func (d *Driver) gateway(ctx context.Context, network string) (string, error) {
	output, err := run(ctx, nil, nil, "network", "inspect", network)
	if isMissing(err) {
		return "", nil
	}
	if err != nil {
		return "", err
	}
	var networks []struct {
		IPAM struct {
			Config []struct {
				Gateway string `json:"Gateway"`
			} `json:"Config"`
		} `json:"IPAM"`
	}
	if err := json.Unmarshal(output, &networks); err != nil || len(networks) != 1 {
		return "", fmt.Errorf("docker network inspect %s: unreadable", network)
	}
	for _, config := range networks[0].IPAM.Config {
		if ip := net.ParseIP(config.Gateway); ip != nil && ip.To4() != nil {
			return config.Gateway, nil
		}
	}
	return "", fmt.Errorf("network %s has no IPv4 gateway", network)
}

// commandError is a docker command that failed, with what it said on stderr.
type commandError struct {
	command string
	err     error
	stderr  string
}

func (e *commandError) Error() string {
	return fmt.Sprintf("docker %s: %v: %s", e.command, e.err, e.stderr)
}

func (e *commandError) Unwrap() error { return e.err }

// isMissing says whether err is docker saying the object is not there.
func isMissing(err error) bool {
	var failed *commandError
	if !errors.As(err, &failed) {
		return false
	}
	return strings.Contains(failed.stderr, "No such") || strings.Contains(failed.stderr, "not found")
}

// run runs docker with args, env (nil: the agent's) and stdin, and answers its standard output.
// The error names the subcommand only: a command line is not logged.
func run(ctx context.Context, env []string, stdin []byte, args ...string) ([]byte, error) {
	command := exec.CommandContext(ctx, "docker", args...)
	command.Env = env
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
		return stdout.Bytes(), &commandError{command: name, err: err, stderr: strings.TrimSpace(stderr.String())}
	}
	return stdout.Bytes(), nil
}
