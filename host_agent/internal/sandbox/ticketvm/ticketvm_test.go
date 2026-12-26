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
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/egress"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/vmsession"
	"github.com/tonypine/symphony/host_agent/internal/vmusage"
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
	// put is what was written into the VMs, by path; serving says their server runs already.
	put     map[string]string
	serving bool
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
	return &mac{t: t, vms: map[string]string{"copy": "stopped", "someone-elses": "running"}, guests: map[string]*vmServer{}, places: 2, free: 100, logged: &syncBuffer{}, put: map[string]string{}}
}

func (m *mac) Run(_ context.Context, stdin io.Reader, program string, args ...string) (string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	line := filepath.Base(program) + " " + strings.Join(args, " ")
	m.lines = append(m.lines, line)
	if m.fail != "" && strings.HasPrefix(line, m.fail) {
		return "", errors.New(m.fail + " failed")
	}
	switch {
	case stdin != nil:
		data, err := io.ReadAll(stdin)
		m.put[args[len(args)-2]] = string(data)
		return "", err
	case m.serving && strings.Contains(line, stateScript):
		return "serving\n", nil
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
	// readying is told as the server readies the VM for a run.
	readying func()
}

func (s *vmServer) Create(context.Context, sandbox.Spec) (sandbox.Sandbox, error) {
	if s.readying != nil {
		s.readying()
	}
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
func (s *vmServer) OpenSession(_ context.Context, opening vmsession.Opening) (vmsession.Carried, error) {
	return nil, errors.New("the VM was asked for a " + opening.Kind)
}
func (s *vmServer) Close() {}
func (s *vmServer) SendRelease(_ context.Context, name, folder string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.said = append(s.said, name+" from "+folder)
	return nil
}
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
	files := m.t.TempDir()
	file := func(name string) string {
		path := filepath.Join(files, name)
		if err := os.WriteFile(path, []byte("the "+name), 0o600); err != nil {
			m.t.Fatal(err)
		}
		return path
	}
	d := &Driver{
		Tart: "/opt/homebrew/bin/tart", Launchctl: "/bin/launchctl", Dir: dir, UID: 501, Run: m, Proxy: proxy,
		Copy: func(context.Context) (string, func(), error) { return "copy", func() {}, nil },
		Place: func(context.Context, string) (func(), error) {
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
		Gateway:      func(string) (string, error) { return "127.0.0.1", nil },
		AgentProgram: file("agent"), CABundle: file("roots"), Releases: "/runners",
		Connect:     func(vm string) Guest { return m.server(vm) },
		StartWithin: time.Second, StopWithin: time.Second, UnusedFor: time.Hour, Poll: time.Millisecond, Log: log.New(m.logged, "", 0),
	}
	// A VM that is being shut down is let come to its end before the test's folder goes.
	m.t.Cleanup(func() {
		d.mu.Lock()
		defer d.mu.Unlock()
		for _, known := range d.tickets {
			known.life.Lock()
			known.life.Unlock()
		}
	})
	return d
}

func specOf(issue, host string) sandbox.Spec {
	return sandbox.Spec{RunID: "run-" + issue, Ticket: sandbox.Ticket{RepoKey: "greet", IssueID: issue}, Egress: []string{host}}
}

const tree = "0123456789abcdef0123456789abcdef01234567"

func started(ended func()) sandbox.RunStart {
	return sandbox.RunStart{RunnerTree: tree, ClaudeCodeVersion: "2.1.0", Ended: ended}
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
	d.Usage = vmusage.NewFollower(&vmusage.Recorder{}, d.Log)
	var readers, readings atomic.Int32
	d.Usage.Stream = func(ctx context.Context, _ func(io.Reader) error, _ string, arguments ...string) error {
		if strings.Join(arguments, " ") != "exec "+greet1+" /usr/bin/sudo -n "+guestProgram+" read-usage" {
			t.Errorf("read by %q", arguments)
		}
		readers.Add(1)
		readings.Add(1)
		<-ctx.Done()
		readings.Add(-1)
		return ctx.Err()
	}
	ends := make(chan struct{}, 2)
	for turn := range 2 {
		box, err := d.Create(ctx, specOf("1", "example.com"))
		if err != nil {
			t.Fatal(err)
		}
		if err := d.StartRunner(ctx, box, started(func() { ends <- struct{}{} })); err != nil {
			t.Fatal(err)
		}
		if state, err := d.Health(ctx, box); err != nil || state != sandbox.StateRunning {
			t.Fatalf("health %q, %v", state, err)
		}
		if _, ended := d.RunnerEnd(box); ended {
			t.Fatal("a runner that runs is said to have ended")
		}
		eventually(t, "what the VM uses is read", func() bool { return int(readers.Load()) == turn+1 && readings.Load() == 1 })
		watch := vmsession.Opening{Kind: "watch", Cols: 1, Rows: 1}
		if _, err := d.OpenSession(ctx, box, watch); err == nil || err.Error() != "the VM was asked for a watch" {
			t.Fatalf("a session in the VM that runs: %v", err)
		}
		m.server(greet1).endRunner()
		<-ends
		if end, ended := d.RunnerEnd(box); !ended || end.Status != "exit status 0" {
			t.Fatalf("end %+v, %t", end, ended)
		}
		eventually(t, "the VM is off", func() bool { return m.state(greet1) == "stopped" })
		eventually(t, "it is read no more", func() bool { return readings.Load() == 0 })
		eventually(t, "it reads stopped", func() bool { state, _ := d.Health(ctx, box); return state == sandbox.StateStopped })
		if _, err := d.OpenSession(ctx, box, watch); !errors.Is(err, errNotRunning) {
			t.Fatalf("a session in a VM that is off: %v", err)
		}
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
	for _, flag := range []string{"--no-graphics", "--no-audio", "--net-softnet-block=out 0.0.0.0/0", fmt.Sprintf("--net-softnet-allow=out proto tcp @host port %d,out proto udp @host port 67", d.ProxyPort)} {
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
	if err := d.StartRunner(ctx, box, started(nil)); err != nil {
		t.Fatal(err)
	}
	m.server(greet1).endRunner()
	eventually(t, "nothing is let through", func() bool { return !allows("two.example.com") })
}

// A new VM's runtimes come from anywhere, as nothing of the ticket's ran in it; once a runner did, only from the known
// sites. A run never reaches anywhere.
func TestAVMIsOpenToInstallRuntimesOnlyWhileNothingOfTheTicketsRanInIt(t *testing.T) {
	m := newMac(t)
	d := m.agent(t.TempDir())
	spec := specOf("1", "example.com")
	spec.Manifest.Toolchain.Runtimes = map[string]string{"node": "22.12.0"}
	allows := func(host string) bool { return d.Proxy.Allows("127.0.0.1", host+":443") }
	var anywhere, node bool
	m.server(greet1).readying = func() { anywhere, node = allows("anywhere.example"), allows("nodejs.org") }
	for run, open := range []bool{true, false} {
		box, err := d.Create(ctx, spec)
		if err != nil {
			t.Fatal(err)
		}
		if anywhere != open || !node {
			t.Fatalf("run %d is readied with any host %t, Node's %t", run, anywhere, node)
		}
		if allows("anywhere.example") || !allows("example.com") {
			t.Fatalf("run %d has more than its allowlist", run)
		}
		if err := d.StartRunner(ctx, box, started(nil)); err != nil {
			t.Fatal(err)
		}
		m.server(greet1).endRunner()
		eventually(t, "the VM is off", func() bool { return m.state(greet1) == "stopped" })
	}
}

// The next run is asked for the moment the last one's end is told, before its VM is off: the VM boots again for it, with
// nothing of the last run left running, and the last run's end does not shut it down.
func TestARunAskedForAtTheEndOfTheLastGetsTheVMBootedAnew(t *testing.T) {
	m := newMac(t)
	d := m.agent(t.TempDir())
	box, err := d.Create(ctx, specOf("1", "example.com"))
	if err != nil {
		t.Fatal(err)
	}
	next := make(chan error, 1)
	if err := d.StartRunner(ctx, box, started(func() {
		_, err := d.Create(ctx, specOf("1", "example.com"))
		next <- err
	})); err != nil {
		t.Fatal(err)
	}
	m.server(greet1).endRunner()
	if err := <-next; err != nil {
		t.Fatal(err)
	}
	if err := d.StartRunner(ctx, box, started(nil)); err != nil {
		t.Fatal(err)
	}
	time.Sleep(30 * time.Millisecond)
	if state, err := d.Health(ctx, box); err != nil || state != sandbox.StateRunning || m.ran("launchctl bootstrap") != 2 {
		t.Fatalf("health %q, %v, booted %d times", state, err, m.ran("launchctl bootstrap"))
	}
}

// The VM runs this agent's own program, told the way out, and has the run's releases before its runner starts; a server
// that runs already, with its run, is left alone.
func TestTheAgentsProgramAndTheRunsReleasesArePutInTheVM(t *testing.T) {
	m := newMac(t)
	d := m.agent(t.TempDir())
	box, err := d.Create(ctx, specOf("1", "example.com"))
	if err != nil {
		t.Fatal(err)
	}
	if err := d.StartRunner(ctx, box, started(nil)); err != nil {
		t.Fatal(err)
	}
	if put := m.put[guestProgram]; put != "the agent" {
		t.Fatalf("the program is %q", put)
	}
	if put := m.put[guestRoots]; put != "the roots" {
		t.Fatalf("the roots are %q", put)
	}
	if job := m.put[guestJob]; !strings.Contains(job, fmt.Sprintf("<string>http://127.0.0.1:%d</string>", d.ProxyPort)) || !strings.Contains(job, "<true/>\n\t<key>StandardOutPath") {
		t.Fatalf("the job is %s", job)
	}
	want := []string{tree + " from /runners/" + tree, "claude-code-2.1.0 from /runners/claude-code-2.1.0"}
	if said := m.server(greet1).said; !slices.Equal(said, want) {
		t.Fatalf("sent %q", said)
	}

	m.serving, m.put = true, map[string]string{}
	if err := m.agent(d.Dir).Recover(ctx, nil); err != nil || len(m.put) != 0 {
		t.Fatalf("put %v, %v", m.put, err)
	}
}

// A Mac whose Symphony has a public certificate has no CA bundle to put in the VM: the runner trusts the VM's own roots.
func TestWithNoCAOfSymphonysTheRunnerTrustsTheVMsOwnRoots(t *testing.T) {
	m := newMac(t)
	d := m.agent(t.TempDir())
	d.CABundle = ""
	if _, err := d.Create(ctx, specOf("1", "example.com")); err != nil {
		t.Fatal(err)
	}
	if put, ok := m.put[guestRoots]; ok {
		t.Fatalf("put roots %q", put)
	}
	if job := m.put[guestJob]; !strings.Contains(job, "<string>-roots</string>\n\t\t<string>/etc/ssl/cert.pem</string>") {
		t.Fatalf("the job is %s", job)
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
	if err := m.server(greet1).StartRunner(ctx, sandbox.Sandbox{}, started(nil)); err != nil {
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
	if err := d.StartRunner(ctx, box, started(func() { close(ended) })); err != nil {
		t.Fatal(err)
	}
	if _, err := m.Run(ctx, nil, "tart", "stop", greet1); err != nil {
		t.Fatal(err)
	}
	<-ended
	if end, _ := d.RunnerEnd(box); end.Status != "its VM stopped" {
		t.Fatalf("end %+v", end)
	}
	eventually(t, "the Mac keeps that it is off", func() bool { kept, _ := d.kept(greet1); return kept.State == "off" })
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
			d.Copy = func(context.Context) (string, func(), error) { return "", nil, errors.New("the copy is being made") }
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

func TestTheMacTakesTicketsOnceThereIsACopyToCloneAVMFrom(t *testing.T) {
	ctx, offered := context.Background(), map[string]string(nil)
	d := &Driver{Offered: func(context.Context) map[string]string { return offered }, PlacesHere: func(context.Context) (int, error) { return 2, nil }}
	if places, err := d.Places(ctx); err != nil || places != 0 || d.Capabilities() != nil {
		t.Fatalf("%d %v with no copy", places, err)
	}
	offered = map[string]string{"xcode": "27.1"}
	if places, err := d.Places(ctx); err != nil || places != 2 || d.Capabilities()["xcode"] != "27.1" {
		t.Fatalf("%d %v", places, err)
	}
}
