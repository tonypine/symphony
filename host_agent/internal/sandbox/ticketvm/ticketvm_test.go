//go:build unix

package ticketvm

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/egress"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// mac is tart and launchctl on a Mac and the VMs they run, held in memory, with the server in each VM.
type mac struct {
	t      *testing.T
	mu     sync.Mutex
	vms    map[string]string
	lines  []string
	fail   string
	guests map[string]*vmServer
	places int
	taken  int
	free   float64
	logged *syncBuffer
}

type syncBuffer struct {
	mu   sync.Mutex
	text bytes.Buffer
}

func (b *syncBuffer) Write(data []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.text.Write(data)
}

func newMac(t *testing.T) *mac {
	return &mac{t: t, vms: map[string]string{"copy": "stopped", "someone-elses": "running"}, guests: map[string]*vmServer{}, places: 2, free: 100, logged: &syncBuffer{}}
}

func (m *mac) Run(_ context.Context, _ io.Reader, program string, args ...string) (string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	line := filepath.Base(program) + " " + strings.Join(args, " ")
	m.lines = append(m.lines, line)
	if m.fail != "" && strings.HasPrefix(line, m.fail) {
		return "", errors.New(m.fail + " failed")
	}
	switch {
	case strings.HasPrefix(line, "tart list"):
		var listed []map[string]string
		for name, state := range m.vms {
			listed = append(listed, map[string]string{"Name": name, "State": state})
		}
		said, _ := json.Marshal(listed)
		return string(said), nil
	case strings.HasPrefix(line, "tart clone"):
		m.vms[args[2]] = "stopped"
	case strings.HasPrefix(line, "launchctl bootstrap"):
		m.vms[strings.TrimSuffix(filepath.Base(args[2]), ".plist")] = "running"
	case strings.HasPrefix(line, "tart ip"):
		// greet-1 is at 127.0.0.1, and so on: each VM has an address of its own.
		return "127.0.0." + args[1][len(args[1])-1:] + "\n", nil
	case strings.HasPrefix(line, "tart exec") && strings.Contains(line, "shutdown"), strings.HasPrefix(line, "tart stop"):
		if m.vms[args[1]] == "running" {
			m.vms[args[1]] = "stopped"
		}
	case strings.HasPrefix(line, "tart delete"):
		delete(m.vms, args[1])
	}
	return "", nil
}

func (m *mac) state(name string) string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.vms[name]
}

func (m *mac) ran(line string) int {
	m.mu.Lock()
	defer m.mu.Unlock()
	count := 0
	for _, ran := range m.lines {
		if strings.HasPrefix(ran, line) {
			count++
		}
	}
	return count
}

// vmServer is the server in one VM. It outlives the drivers that connect to it.
type vmServer struct {
	mu      sync.Mutex
	runner  chan struct{}
	started int
	fails   error
	said    []string
}

func (s *vmServer) Create(context.Context, sandbox.Spec) (sandbox.Sandbox, error) {
	return sandbox.Sandbox{}, s.fails
}
func (s *vmServer) StartRunner(context.Context, sandbox.Sandbox, sandbox.RunStart) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.fails != nil {
		return s.fails
	}
	s.started++
	s.runner = make(chan struct{})
	return nil
}
func (s *vmServer) Deliver(_ context.Context, _ sandbox.Sandbox, message sandbox.ControlMessage) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.said = append(s.said, message.Type)
	return nil
}
func (s *vmServer) Stop(context.Context, sandbox.Sandbox) error   { s.endRunner(); return nil }
func (s *vmServer) Remove(context.Context, sandbox.Sandbox) error { return nil }
func (s *vmServer) Close()                                        {}
func (s *vmServer) Health(context.Context, sandbox.Sandbox) (sandbox.State, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.runner == nil {
		return sandbox.StateIdle, nil
	}
	select {
	case <-s.runner:
		return sandbox.StateIdle, nil
	default:
		return sandbox.StateRunning, nil
	}
}
func (s *vmServer) AwaitRunnerEnd(ctx context.Context, _ sandbox.Sandbox) (sandbox.RunnerEnd, bool, error) {
	s.mu.Lock()
	runner := s.runner
	s.mu.Unlock()
	if runner == nil {
		return sandbox.RunnerEnd{}, false, nil
	}
	select {
	case <-runner:
		return sandbox.RunnerEnd{Status: "exit status 0"}, true, nil
	case <-ctx.Done():
		return sandbox.RunnerEnd{}, false, ctx.Err()
	}
}
func (s *vmServer) endRunner() {
	s.mu.Lock()
	defer s.mu.Unlock()
	close(s.runner)
}

func (m *mac) server(vm string) *vmServer {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.guests[vm] == nil {
		m.guests[vm] = &vmServer{}
	}
	return m.guests[vm]
}

// agent is an agent's driver on the Mac: a second one on the same folder is the agent started again.
func (m *mac) agent(dir string) *Driver {
	proxy := egress.New(log.New(io.Discard, "", 0))
	m.t.Cleanup(proxy.Close)
	return &Driver{
		Tart: "/opt/homebrew/bin/tart", Launchctl: "/bin/launchctl", Dir: dir, UID: 501, Run: m, Proxy: proxy,
		Copy: func(context.Context) (string, error) { return "copy", nil },
		Place: func(context.Context) (func(), error) {
			m.mu.Lock()
			defer m.mu.Unlock()
			if m.places == 0 {
				return nil, errors.New("two macOS VMs run on this Mac")
			}
			m.taken++
			return func() {}, nil
		},
		Size:       func() Size { return Size{CPUs: 6, MemoryMB: 8192} },
		FreeDiskGB: func() (float64, error) { return m.free, nil }, DiskFloorGB: 20,
		Gateway:     func(string) (string, error) { return "127.0.0.1", nil },
		Serve:       func(context.Context, string) error { return nil },
		Connect:     func(vm string) Guest { return m.server(vm) },
		StartWithin: time.Second, StopWithin: time.Second, UnusedFor: time.Hour, Poll: time.Millisecond, Log: log.New(m.logged, "", 0),
	}
}

func specOf(issue, host string) sandbox.Spec {
	return sandbox.Spec{RunID: "run-" + issue, Ticket: sandbox.Ticket{RepoKey: "greet", IssueID: issue}, Egress: []string{host}}
}

func eventually(t *testing.T, what string, is func() bool) {
	t.Helper()
	for range 2000 {
		if is() {
			return
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatal("never: " + what)
}

var ctx = context.Background()

const greet1 = NamePrefix + "greet-1"

// A ticket's life: its first run makes its VM, the VM goes off at the run's end and holds the work, the next run goes on in
// it, and the ticket's end deletes it with all the Mac kept of it.
func TestATicketsVMIsMadeOnceOnOnlyWhileARunGoesOnAndGoneWithTheTicket(t *testing.T) {
	m := newMac(t)
	d := m.agent(t.TempDir())
	ends := make(chan struct{}, 2)
	for range 2 {
		box, err := d.Create(ctx, specOf("1", "example.com"))
		if err != nil {
			t.Fatal(err)
		}
		if err := d.StartRunner(ctx, box, sandbox.RunStart{Ended: func() { ends <- struct{}{} }}); err != nil {
			t.Fatal(err)
		}
		if state, err := d.Health(ctx, box); err != nil || state != sandbox.StateRunning {
			t.Fatalf("health %q, %v", state, err)
		}
		if _, ended := d.RunnerEnd(box); ended {
			t.Fatal("a runner that runs is said to have ended")
		}
		m.server(greet1).endRunner()
		<-ends
		if end, ended := d.RunnerEnd(box); !ended || end.Status != "exit status 0" {
			t.Fatalf("end %+v, %t", end, ended)
		}
		eventually(t, "the VM is off", func() bool { return m.state(greet1) == "stopped" })
		eventually(t, "it reads stopped", func() bool { state, _ := d.Health(ctx, box); return state == sandbox.StateStopped })
	}
	if clones := m.ran("tart clone copy " + greet1); clones != 1 {
		t.Fatalf("cloned %d times", clones)
	}

	if err := d.Remove(ctx, sandbox.Sandbox{Key: "greet-1"}); err != nil {
		t.Fatal(err)
	}
	if left, _ := os.ReadDir(d.Dir); m.state(greet1) != "" || len(left) != 0 {
		t.Fatalf("the VM is %q, the Mac keeps %v", m.state(greet1), left)
	}
	if state, err := d.Health(ctx, sandbox.Sandbox{Key: "greet-1"}); err != nil || state != sandbox.StateMissing {
		t.Fatalf("health %q, %v", state, err)
	}
	if m.state("someone-elses") != "running" {
		t.Fatal("another VM was touched")
	}
}

// The VM reaches the proxy's port alone, and through it the run's allowlist, each run's own; nothing once it is off.
func TestATicketsVMReachesItsRunsAllowlistThroughTheProxyAndNothingElse(t *testing.T) {
	m := newMac(t)
	d := m.agent(t.TempDir())
	box, err := d.Create(ctx, specOf("1", "one.example.com"))
	if err != nil {
		t.Fatal(err)
	}
	job, err := os.ReadFile(filepath.Join(d.Dir, greet1+".plist"))
	if err != nil {
		t.Fatal(err)
	}
	for _, flag := range []string{"--net-softnet-block=out 0.0.0.0/0", fmt.Sprintf("--net-softnet-allow=out proto tcp @host port %d,out proto udp @host port 67", d.ProxyPort)} {
		if !strings.Contains(string(job), "<string>"+flag+"</string>") {
			t.Fatalf("no %q in\n%s", flag, job)
		}
	}
	allows := func(host string) bool { return d.Proxy.Allows("127.0.0.1", host+":443") }
	if !allows("one.example.com") || allows("two.example.com") {
		t.Fatal("not the run's allowlist")
	}
	if _, err := d.Create(ctx, specOf("1", "two.example.com")); err != nil || allows("one.example.com") || !allows("two.example.com") {
		t.Fatalf("not the next run's allowlist: %v", err)
	}
	if err := d.StartRunner(ctx, box, sandbox.RunStart{}); err != nil {
		t.Fatal(err)
	}
	m.server(greet1).endRunner()
	eventually(t, "nothing is let through", func() bool { return !allows("two.example.com") })
}

// The next run is asked for the moment the last one's end is told, before its VM is off: it keeps the VM.
func TestARunAskedForAtTheEndOfTheLastKeepsItsVM(t *testing.T) {
	m := newMac(t)
	d := m.agent(t.TempDir())
	box, err := d.Create(ctx, specOf("1", "example.com"))
	if err != nil {
		t.Fatal(err)
	}
	next := make(chan error, 1)
	if err := d.StartRunner(ctx, box, sandbox.RunStart{Ended: func() {
		_, err := d.Create(ctx, specOf("1", "example.com"))
		next <- err
	}}); err != nil {
		t.Fatal(err)
	}
	m.server(greet1).endRunner()
	if err := <-next; err != nil {
		t.Fatal(err)
	}
	if err := d.StartRunner(ctx, box, sandbox.RunStart{}); err != nil {
		t.Fatal(err)
	}
	time.Sleep(30 * time.Millisecond)
	if state, err := d.Health(ctx, box); err != nil || state != sandbox.StateRunning || m.ran("launchctl bootstrap") != 1 {
		t.Fatalf("health %q, %v, started %d times", state, err, m.ran("launchctl bootstrap"))
	}
}

func TestAVMWhoseRunnerNeverStartedIsShutDown(t *testing.T) {
	m := newMac(t)
	d := m.agent(t.TempDir())
	d.UnusedFor = 5 * time.Millisecond
	if _, err := d.Create(ctx, specOf("1", "example.com")); err != nil {
		t.Fatal(err)
	}
	eventually(t, "the VM is off", func() bool { return m.state(greet1) == "stopped" })
}

// The agent is replaced while runs go on: the next one opens each VM's way out again and tells the runs' ends; a VM with
// no runner is shut down, and nobody else's is touched.
func TestAnAgentStartedAgainTakesTheRunningTicketsOn(t *testing.T) {
	m, dir := newMac(t), t.TempDir()
	first := m.agent(dir)
	for _, issue := range []string{"1", "2"} {
		if _, err := first.Create(ctx, specOf(issue, "example.com")); err != nil {
			t.Fatal(err)
		}
	}
	// Started behind the first agent's back, as it is gone before the end.
	if err := m.server(greet1).StartRunner(ctx, sandbox.Sandbox{}, sandbox.RunStart{}); err != nil {
		t.Fatal(err)
	}

	second, told := m.agent(dir), make(chan struct{}, 1)
	if err := second.Recover(ctx, func() { told <- struct{}{} }); err != nil {
		t.Fatal(err)
	}
	box := sandbox.Sandbox{Key: "greet-1"}
	if state, err := second.Health(ctx, box); err != nil || state != sandbox.StateRunning || !second.Proxy.Allows("127.0.0.1", "example.com:443") {
		t.Fatalf("health %q, %v", state, err)
	}
	if m.state(NamePrefix+"greet-2") != "stopped" || m.state("someone-elses") != "running" {
		t.Fatalf("the VM with no runner is %q, another's %q", m.state(NamePrefix+"greet-2"), m.state("someone-elses"))
	}
	m.server(greet1).endRunner()
	<-told
	if _, ended := second.RunnerEnd(box); !ended {
		t.Fatal("the end is not known")
	}
	eventually(t, "the VM is off", func() bool { return m.state(greet1) == "stopped" })
}

func TestAVMThatStopsUnderItsRunnerEndsTheRunner(t *testing.T) {
	m := newMac(t)
	d := m.agent(t.TempDir())
	box, err := d.Create(ctx, specOf("1", "example.com"))
	if err != nil {
		t.Fatal(err)
	}
	gone := &goneGuest{Guest: m.server(greet1)}
	d.ticket(box.Key).guest = gone
	ended := make(chan struct{})
	if err := d.StartRunner(ctx, box, sandbox.RunStart{Ended: func() { close(ended) }}); err != nil {
		t.Fatal(err)
	}
	if _, err := m.Run(ctx, nil, "tart", "stop", greet1); err != nil {
		t.Fatal(err)
	}
	<-ended
	if end, _ := d.RunnerEnd(box); end.Status != "its VM stopped" {
		t.Fatalf("end %+v", end)
	}
}

// goneGuest is a VM's server that no longer answers.
type goneGuest struct{ Guest }

func (goneGuest) AwaitRunnerEnd(context.Context, sandbox.Sandbox) (sandbox.RunnerEnd, bool, error) {
	return sandbox.RunnerEnd{}, false, errors.New("the ticket's VM does not answer")
}

// A run that can't have its VM says why, and leaves none running.
func TestAStartThatFailsSaysWhyAndLeavesNoVMRunning(t *testing.T) {
	for name, broken := range map[string]struct {
		breaks func(*mac, *Driver)
		says   string
	}{
		"no place":    {func(m *mac, _ *Driver) { m.places = 0 }, "two macOS VMs run on this Mac"},
		"a full disk": {func(m *mac, _ *Driver) { m.free = 7 }, "this Mac has 7 GB of free disk"},
		"no copy yet": {func(_ *mac, d *Driver) {
			d.Copy = func(context.Context) (string, error) { return "", errors.New("the copy is being made") }
		}, "the copy is being made"},
		"a silent guest":  {func(m *mac, d *Driver) { m.fail, d.StartWithin = "tart exec", 5*time.Millisecond }, "did not answer within"},
		"no address":      {func(m *mac, _ *Driver) { m.fail = "tart ip" }, "has no address"},
		"a failed server": {func(m *mac, _ *Driver) { m.server(greet1).fails = errors.New("the workspace is broken") }, "the workspace is broken"},
	} {
		t.Run(name, func(t *testing.T) {
			m := newMac(t)
			d := m.agent(t.TempDir())
			broken.breaks(m, d)
			_, err := d.Create(ctx, specOf("1", "example.com"))
			if err == nil || !strings.Contains(err.Error(), broken.says) {
				t.Fatalf("said %v", err)
			}
			if m.state(greet1) == "running" {
				t.Fatal("the VM runs")
			}
		})
	}
}
