//go:build !windows

// Package vmuser is the sandbox driver inside a ticket's VM (package ticketvm makes the VM, package guest carries the calls to
// it): the VM is the sandbox, and one account, User, owns the ticket's files, runs its runner and is at the desktop. It
// runs as root in the VM, holds no credential of Symphony's, and starts a runner once per boot of the VM, so nothing an
// earlier run left is there to be ended.
package vmuser

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/packagecache"
	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/runtimecache"
)

// RunnerMark is in the environment of the runner and of all it starts, which tells them from what a UI session left on the
// desktop of the same user.
const RunnerMark = "SYMPHONY_RUNNER_PROCESS=1"

const (
	searchPath     = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
	controlTimeout = 10 * time.Second
	controlSocket  = "control.sock"
	// AgentSocket is the socket beside the control socket that the runner asks for the desktop on.
	AgentSocket = "desktop.sock"
	runnerLog   = "runner.log"
	loopback    = "localhost,127.0.0.1,::1"
)

// Driver is the VM's one sandbox.
type Driver struct {
	// UID and GID are User's, whose home is Home.
	User, Home string
	UID, GID   int
	// Releases holds the runner releases and Claude Codes the Mac sent, each in its folder.
	Releases string
	// State is root's own: the runner's log and the runtime cache's notes. Control holds the sockets, User's folder.
	State, Control string
	// Proxy is the VM's way out, "http://<the Mac's address>:<port>"; CABundle the roots the runner trusts.
	Proxy, CABundle string
	// Runtimes is the VM's runtime cache, filled with Mise.
	Runtimes *runtimecache.Cache
	Mise     string
	// AsUser starts the command that follows as User in its desktop session.
	AsUser []string
	// Desktop is what the runner of a ticket asks of the desktop; nil answers nothing.
	Desktop func(ticket string) http.Handler
	Log     *log.Logger

	mu      sync.Mutex
	started bool
	// runner is the runner's process while it runs.
	runner *os.Process
	end    *sandbox.RunnerEnd
	agent  *http.Server
}

// Create fills the VM's runtimes and makes the run's folders and the agent's socket.
func (d *Driver) Create(ctx context.Context, spec sandbox.Spec) (sandbox.Sandbox, error) {
	box := sandbox.Sandbox{Key: spec.SandboxKey()}
	if err := sandbox.CheckName(box.Key); err != nil {
		return sandbox.Sandbox{}, err
	}
	if err := d.FillRuntimes(ctx, spec.Manifest.Toolchain.Runtimes); err != nil {
		return box, err
	}
	if err := os.MkdirAll(d.State, 0o700); err != nil {
		return box, err
	}
	if err := os.MkdirAll(d.Control, 0o700); err != nil {
		return box, err
	}
	if err := os.Lchown(d.Control, d.UID, d.GID); err != nil {
		return box, err
	}
	for _, folder := range []string{d.Home, filepath.Join(d.Home, ".tmp")} {
		if err := os.Mkdir(folder, 0o700); err == nil {
			err = os.Lchown(folder, d.UID, d.GID)
		} else if !errors.Is(err, os.ErrExist) {
			return box, err
		}
	}
	return box, d.serveDesktop(box.Key)
}

// FillRuntimes installs in the VM those of runtimes (tool -> version) it has not.
func (d *Driver) FillRuntimes(ctx context.Context, runtimes map[string]string) error {
	if len(runtimes) == 0 {
		return nil
	}
	return d.Runtimes.Fill(ctx, installer{driver: d}, runtimes)
}

func (d *Driver) serveDesktop(ticket string) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.Desktop == nil || d.agent != nil {
		return nil
	}
	path := filepath.Join(d.Control, AgentSocket)
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	listener, err := net.Listen("unix", path)
	if err != nil {
		return fmt.Errorf("the desktop socket: %w", err)
	}
	if err := os.Lchown(path, d.UID, d.GID); err != nil {
		listener.Close()
		return err
	}
	d.agent = &http.Server{Handler: d.Desktop(ticket), ReadHeaderTimeout: controlTimeout}
	go func(server *http.Server) { _ = server.Serve(listener) }(d.agent)
	return nil
}

// Close stops the desktop socket.
func (d *Driver) Close() {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.agent != nil {
		d.agent.Close()
		d.agent = nil
	}
}

// ErrStartedBefore refuses a second runner in one boot of the VM.
var ErrStartedBefore = errors.New("a runner started in the ticket's VM since it booted: it boots again for the next one")

// runnerScript copies the runtime cache's version lists ($1/versions) into the user's mise cache, so mise resolves the
// run's runtimes to the ones the VM has without asking, and runs the runner.
const runnerScript = `cache="$HOME/Library/Caches/mise"; mkdir -p "$cache" && cp -R "$1/versions/." "$cache/" 2>/dev/null; shift; exec "$@"`

// StartRunner starts the run's runner as User.
func (d *Driver) StartRunner(_ context.Context, _ sandbox.Sandbox, start sandbox.RunStart) error {
	if err := errors.Join(runnerrelease.CheckTree(start.RunnerTree), runnerrelease.CheckClaudeCodeVersion(start.ClaudeCodeVersion)); err != nil {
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
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.started {
		return ErrStartedBefore
	}
	spec, err := d.writeSpec(start.Spec)
	if err != nil {
		return fmt.Errorf("writing the spec: %w", err)
	}
	logPath := filepath.Join(d.State, runnerLog)
	output, err := os.OpenFile(logPath, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	runnerBin := filepath.Join(d.Releases, start.RunnerTree, "bin")
	claudeBin := filepath.Join(d.Releases, runnerrelease.ClaudeCodeFolder(start.ClaudeCodeVersion), "bin")
	argv := append(append([]string(nil), d.AsUser...), "/bin/sh", "-c", runnerScript, "runner", d.Runtimes.Shared,
		filepath.Join(runnerBin, "symphony_runner"), "start", "--spec", spec, "--control", filepath.Join(d.Control, controlSocket))
	env := append(d.userEnv(runnerBin+":"+claudeBin+":"+searchPath),
		// The version is Symphony's pin: Claude Code's own updater stays off.
		"DISABLE_AUTOUPDATER=1", RunnerMark, packagecache.Environment(d.Proxy))
	for _, name := range names {
		env = append(env, name+"="+start.Env[name])
	}
	// Not tied to the call: the runner outlives it, and the agent that made it.
	command := exec.Command(argv[0], argv[1:]...)
	command.Dir, command.Env = "/", env
	command.Stdout, command.Stderr = output, output
	command.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := command.Start(); err != nil {
		output.Close()
		return fmt.Errorf("starting the runner: %w", err)
	}
	d.started, d.runner = true, command.Process
	go func() {
		status := "exit status 0"
		if err := command.Wait(); err != nil {
			status = err.Error()
		}
		output.Close()
		d.Log.Printf("the runner ended (%s)", status)
		end := sandbox.RunnerEnd{Status: status, Output: sandbox.OutputTail(endOf(logPath), start.Env)}
		d.mu.Lock()
		d.end, d.runner = &end, nil
		d.mu.Unlock()
		if start.Ended != nil {
			start.Ended()
		}
	}()
	return nil
}

// userEnv is the environment of what runs as User: the proxy for what leaves the VM, the loopback straight.
func (d *Driver) userEnv(path string) []string {
	return append([]string{"HOME=" + d.Home, "USER=" + d.User, "LOGNAME=" + d.User, "SHELL=/bin/sh", "PATH=" + path, "LANG=en_US.UTF-8"}, d.WayOut()...)
}

// WayOut is the environment that leads a program out of the VM: the proxy and the roots.
func (d *Driver) WayOut() []string {
	return append(d.proxyEnv(), "HEX_CACERTS_PATH="+d.CABundle, "SSL_CERT_FILE="+d.CABundle, "NODE_EXTRA_CA_CERTS="+d.CABundle, "GIT_SSL_CAINFO="+d.CABundle)
}

func (d *Driver) proxyEnv() []string {
	return []string{"HTTPS_PROXY=" + d.Proxy, "https_proxy=" + d.Proxy, "HTTP_PROXY=" + d.Proxy, "http_proxy=" + d.Proxy,
		"NO_PROXY=" + loopback, "no_proxy=" + loopback}
}

// writeSpec writes the run spec where User reads it: in the control folder, made anew, as User may have put a link there.
func (d *Driver) writeSpec(spec []byte) (string, error) {
	file, err := os.CreateTemp(d.Control, "spec-*.json")
	if err != nil {
		return "", err
	}
	_, err = file.Write(spec)
	if err = errors.Join(err, file.Chown(d.UID, d.GID), file.Close()); err != nil {
		return "", errors.Join(err, os.Remove(file.Name()))
	}
	return file.Name(), nil
}

// endOf is the last 64 KB of the file at path; "" when it can't be read.
func endOf(path string) string {
	file, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer file.Close()
	if info, err := file.Stat(); err == nil && info.Size() > 64<<10 {
		_, _ = file.Seek(-64<<10, io.SeekEnd)
	}
	text, _ := io.ReadAll(io.LimitReader(file, 64<<10))
	return string(text)
}

// RunnerEnd is how the runner of this boot ended, false while it runs or before it started.
func (d *Driver) RunnerEnd(sandbox.Sandbox) (sandbox.RunnerEnd, bool) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.end == nil {
		return sandbox.RunnerEnd{}, false
	}
	return *d.end, true
}

func (d *Driver) dial(ctx context.Context) (net.Conn, error) {
	ctx, cancel := context.WithTimeout(ctx, controlTimeout)
	defer cancel()
	return sandbox.DialControl(ctx, filepath.Join(d.Control, controlSocket), d.UID)
}

// Deliver writes message as one line of JSON to the runner's control socket.
func (d *Driver) Deliver(ctx context.Context, _ sandbox.Sandbox, message sandbox.ControlMessage) error {
	connection, err := d.dial(ctx)
	if err != nil {
		return err
	}
	defer connection.Close()
	line, err := json.Marshal(message)
	if err != nil {
		return err
	}
	_ = connection.SetWriteDeadline(time.Now().Add(controlTimeout))
	_, err = connection.Write(append(line, '\n'))
	return err
}

// Stop tells the runner to stop. One that does not listen yet is ended; with none there is nothing to stop.
func (d *Driver) Stop(ctx context.Context, box sandbox.Sandbox) error {
	if err := d.Deliver(ctx, box, sandbox.ControlMessage{Type: sandbox.ControlStop}); err == nil {
		return nil
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.runner == nil {
		return nil
	}
	return syscall.Kill(-d.runner.Pid, syscall.SIGTERM)
}

// Remove has nothing to remove: the ticket's VM goes with all of it.
func (d *Driver) Remove(context.Context, sandbox.Sandbox) error { return nil }

// Health is running while the runner's process runs, which it does before it listens, or while a runner this program did
// not start answers on the control socket (one of before it was started again); else idle.
func (d *Driver) Health(ctx context.Context, _ sandbox.Sandbox) (sandbox.State, error) {
	d.mu.Lock()
	runs := d.runner != nil
	d.mu.Unlock()
	if runs {
		return sandbox.StateRunning, nil
	}
	connection, err := d.dial(ctx)
	if err != nil {
		return sandbox.StateIdle, nil
	}
	connection.Close()
	return sandbox.StateRunning, nil
}

// installer fills the VM's runtimes with its mise, as root: the wall around what a runtime's install runs is the VM's.
type installer struct{ driver *Driver }

func (i installer) Registry(ctx context.Context, name string) ([]byte, error) {
	fresh, err := os.MkdirTemp("", "registry-")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(fresh)
	var said bytes.Buffer
	err = i.driver.runMise(ctx, fresh, nil, &said, io.Discard, "registry", "--json", name)
	return said.Bytes(), err
}

func (i installer) Install(ctx context.Context, fresh, name string, versions []string, dependencies map[string]string) ([]byte, error) {
	args := []string{"install", "--shared", filepath.Join(fresh, "installs")}
	for _, version := range versions {
		args = append(args, name+"@"+version)
	}
	var said bytes.Buffer
	err := i.driver.runMise(ctx, fresh, runtimecache.DependencyEnv(dependencies), &said, &said, args...)
	return said.Bytes(), err
}

func (d *Driver) runMise(ctx context.Context, fresh string, env []string, stdout, stderr io.Writer, args ...string) error {
	home, temporary := filepath.Join(fresh, "home"), filepath.Join(fresh, "tmp")
	for _, folder := range []string{home, temporary} {
		if err := os.MkdirAll(folder, 0o700); err != nil {
			return err
		}
	}
	command := exec.CommandContext(ctx, d.Mise, args...)
	command.Dir = fresh
	command.Env = append([]string{"HOME=" + home, "TMPDIR=" + temporary, "PATH=" + searchPath, "LANG=en_US.UTF-8", "SSL_CERT_FILE=" + d.CABundle,
		"MISE_DATA_DIR=" + filepath.Join(fresh, "data"), "MISE_CACHE_DIR=" + filepath.Join(fresh, "cache"), "MISE_CONFIG_DIR=" + filepath.Join(fresh, "config"),
		"MISE_SHARED_INSTALL_DIRS=" + filepath.Join(fresh, "installs") + ":" + d.Runtimes.Installs(),
		"MISE_DISABLE_BACKENDS=" + runtimecache.CodeBackends}, d.proxyEnv()...)
	command.Env = append(append(command.Env, runtimecache.FillSettings...), env...)
	command.Stdout, command.Stderr = stdout, stderr
	command.WaitDelay = 5 * time.Second
	return command.Run()
}

// AsUserInSession is the command line that runs what follows as uid and gid, in that user's desktop session, in folder:
// the agent's own as-user, under launchctl.
func AsUserInSession(agent string, uid, gid int, folder string) []string {
	id := strconv.Itoa(uid)
	return []string{"/bin/launchctl", "asuser", id, agent, "as-user", id, strconv.Itoa(gid), "--dir", folder, "--"}
}

// CheckProxy refuses a proxy that is not a plain address of the Mac's.
func CheckProxy(proxy string) error {
	host, port, err := net.SplitHostPort(strings.TrimPrefix(proxy, "http://"))
	if err != nil || net.ParseIP(host) == nil {
		return fmt.Errorf("%.60q is not a proxy's address", proxy)
	}
	if number, err := strconv.Atoi(port); err != nil || number < 1 || number > 65535 {
		return fmt.Errorf("%.60q is not a proxy's address", proxy)
	}
	return nil
}
