//go:build unix

package guest

import (
	"context"
	"errors"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// TestMain is also the program Dial runs in these tests, as `tart exec` runs the agent's in a VM.
func TestMain(m *testing.M) {
	if path := os.Getenv("GUEST_TEST_BRIDGE"); path != "" {
		if err := Bridge(path, os.Stdin, os.Stdout); err != nil {
			os.Stderr.WriteString(err.Error() + "\n")
			os.Exit(1)
		}
		os.Exit(0)
	}
	os.Exit(m.Run())
}

// recordingDriver keeps what it was asked, and ends its runner when a test says so.
type recordingDriver struct {
	mu        sync.Mutex
	spec      sandbox.Spec
	start     sandbox.RunStart
	delivered []sandbox.ControlMessage
	asked     []string
	state     sandbox.State
	end       *sandbox.RunnerEnd
	fails     error
}

func (d *recordingDriver) did(what string) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.asked = append(d.asked, what)
	return d.fails
}

func (d *recordingDriver) Create(_ context.Context, spec sandbox.Spec) (sandbox.Sandbox, error) {
	d.spec = spec
	return sandbox.Sandbox{Key: spec.SandboxKey()}, d.did("create")
}
func (d *recordingDriver) StartRunner(_ context.Context, box sandbox.Sandbox, start sandbox.RunStart) error {
	d.start = start
	return d.did("start " + box.Key)
}
func (d *recordingDriver) Deliver(_ context.Context, box sandbox.Sandbox, message sandbox.ControlMessage) error {
	d.delivered = append(d.delivered, message)
	return d.did("deliver " + box.Key)
}
func (d *recordingDriver) Stop(_ context.Context, box sandbox.Sandbox) error {
	return d.did("stop " + box.Key)
}
func (d *recordingDriver) Remove(_ context.Context, box sandbox.Sandbox) error {
	return d.did("remove " + box.Key)
}
func (d *recordingDriver) Health(_ context.Context, box sandbox.Sandbox) (sandbox.State, error) {
	return d.state, d.did("health " + box.Key)
}
func (d *recordingDriver) RunnerEnd(sandbox.Sandbox) (sandbox.RunnerEnd, bool) {
	if d.end == nil {
		return sandbox.RunnerEnd{}, false
	}
	return *d.end, true
}

// link serves driver on a socket and answers a client that reaches it as the Mac reaches a VM: through a program.
func link(t *testing.T, driver Driver) (connect func() *Client) {
	t.Helper()
	return linkTo(t, &Server{Driver: driver})
}

func linkTo(t *testing.T, served *Server) (connect func() *Client) {
	t.Helper()
	folder, err := os.MkdirTemp("/tmp", "guest")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(folder) })
	socket := filepath.Join(folder, "s")
	listener, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	served.Releases = filepath.Join(folder, "releases")
	server := &http.Server{Handler: served}
	go func() { _ = server.Serve(listener) }()
	t.Cleanup(func() { server.Close() })
	t.Setenv("GUEST_TEST_BRIDGE", socket)
	return func() *Client {
		client := NewClient(func(ctx context.Context) (net.Conn, error) { return Dial(ctx, os.Args[0]) })
		t.Cleanup(client.Close)
		return client
	}
}

var box = sandbox.Sandbox{Key: "greet-1"}

func TestEachCallReachesTheDriverInTheVMAsItWasMade(t *testing.T) {
	driver := &recordingDriver{state: sandbox.StateIdle}
	client, ctx := link(t, driver)(), context.Background()

	spec := sandbox.Spec{RunID: "run-1", Ticket: sandbox.Ticket{RepoKey: "greet", IssueID: "1"}, Limits: sandbox.Limits{CPUs: 6, MemoryMB: 8192},
		Egress: []string{"example.com"}, InternetAccess: "open"}
	made, err := client.Create(ctx, spec)
	if err != nil || made != box || !reflect.DeepEqual(driver.spec, spec) {
		t.Fatalf("made %v, %v, of %+v", made, err, driver.spec)
	}
	start := sandbox.RunStart{Spec: []byte("{\"a\": \"\x00é\"}"), Env: map[string]string{"TOKEN": "a\nb"}, RunnerTree: "tree", ClaudeCodeVersion: "2.1.0"}
	if err := client.StartRunner(ctx, box, start); err != nil {
		t.Fatal(err)
	}
	driver.start.Ended = nil
	if !reflect.DeepEqual(driver.start, start) {
		t.Fatalf("started with %+v", driver.start)
	}
	message := sandbox.ControlMessage{Type: sandbox.ControlAnswer, QuestionID: "q", Answer: []byte(`{"option":"yes"}`)}
	if err := client.Deliver(ctx, box, message); err != nil || !reflect.DeepEqual(driver.delivered, []sandbox.ControlMessage{message}) {
		t.Fatalf("delivered %+v, %v", driver.delivered, err)
	}
	if state, err := client.Health(ctx, box); err != nil || state != sandbox.StateIdle {
		t.Fatalf("health %q, %v", state, err)
	}
	if err := errors.Join(client.Stop(ctx, box), client.Remove(ctx, box)); err != nil {
		t.Fatal(err)
	}
	want := []string{"create", "start greet-1", "deliver greet-1", "health greet-1", "stop greet-1", "remove greet-1"}
	if !reflect.DeepEqual(driver.asked, want) {
		t.Fatalf("asked %q", driver.asked)
	}
}

// The agent is replaced by its next build while a run goes on: the next one learns the end the first never heard.
func TestARunnersEndIsToldToTheAgentThatConnectsAfterTheOneThatStartedIt(t *testing.T) {
	driver := &recordingDriver{}
	connect := link(t, driver)
	first := connect()
	if err := first.StartRunner(context.Background(), box, sandbox.RunStart{}); err != nil {
		t.Fatal(err)
	}
	gone, leave := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer leave()
	if _, _, err := first.AwaitRunnerEnd(gone, box); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("a runner that goes on: %v", err)
	}
	first.Close()

	driver.end = &sandbox.RunnerEnd{Status: "exit status 3", Output: "the disk is full"}
	driver.start.Ended()

	if end, known, err := connect().AwaitRunnerEnd(context.Background(), box); err != nil || !known || end != *driver.end {
		t.Fatalf("end %+v, known %t, %v", end, known, err)
	}
	if _, known, err := connect().AwaitRunnerEnd(context.Background(), sandbox.Sandbox{Key: "other-1"}); err != nil || known {
		t.Fatalf("the end of a runner never started: known %t, %v", known, err)
	}
}

func TestAFailureInTheVMIsToldWithItsReason(t *testing.T) {
	driver := &recordingDriver{fails: errors.New("the disk is full")}
	client := link(t, driver)()
	if err := client.Stop(context.Background(), box); err == nil || err.Error() != "the disk is full" {
		t.Fatalf("said %v", err)
	}
	driver.fails = &sandbox.RuntimeError{Reason: "no Node 99"}
	_, err := client.Create(context.Background(), sandbox.Spec{})
	var runtime *sandbox.RuntimeError
	if !errors.As(err, &runtime) || runtime.Reason != "no Node 99" {
		t.Fatalf("said %v", err)
	}
	// A start that failed left no runner to wait for.
	if err := client.StartRunner(context.Background(), box, sandbox.RunStart{}); err == nil {
		t.Fatal("started")
	}
	if _, known, err := client.AwaitRunnerEnd(context.Background(), box); err != nil || known {
		t.Fatalf("known %t, %v", known, err)
	}
}

// A release goes into the VM whole, once.
func TestAReleaseIsSentToTheVMOnce(t *testing.T) {
	client := link(t, &recordingDriver{})()
	folder := t.TempDir()
	if err := errors.Join(os.Mkdir(filepath.Join(folder, "bin"), 0o755),
		os.WriteFile(filepath.Join(folder, "bin", "runner"), []byte(strings.Repeat("run", 1<<20)), 0o755),
		os.Symlink("runner", filepath.Join(folder, "bin", "link"))); err != nil {
		t.Fatal(err)
	}
	if err := client.SendRelease(context.Background(), "tree", folder); err != nil {
		t.Fatal(err)
	}
	unpacked := filepath.Join(filepath.Dir(os.Getenv("GUEST_TEST_BRIDGE")), "releases", "tree", "bin", "link")
	if sent, err := os.ReadFile(unpacked); err != nil || len(sent) != 3<<20 {
		t.Fatalf("sent %d bytes, %v", len(sent), err)
	}
	if err := client.SendRelease(context.Background(), "tree", "/no/such/folder"); err != nil {
		t.Fatalf("sent again: %v", err)
	}
	if err := client.SendRelease(context.Background(), "other", "/no/such/folder"); err == nil {
		t.Fatal("a release that is not there was sent")
	}
	if err := client.SendRelease(context.Background(), "..", folder); err == nil {
		t.Fatal("a release was sent outside the folder")
	}
}

// What a ticket's code can make its VM say is held to what it should be.
func TestAnAnswerThatIsNoneOfAVMsIsRefused(t *testing.T) {
	client := link(t, &recordingDriver{state: "on fire"})()
	if _, err := client.Health(context.Background(), box); err == nil || !strings.Contains(err.Error(), "a state that is none") {
		t.Fatalf("said %v", err)
	}
	driver := &recordingDriver{end: &sandbox.RunnerEnd{Output: strings.Repeat("x", answerLimit)}}
	client = link(t, driver)()
	if err := client.StartRunner(context.Background(), box, sandbox.RunStart{}); err != nil {
		t.Fatal(err)
	}
	driver.start.Ended()
	if _, _, err := client.AwaitRunnerEnd(context.Background(), box); err == nil || !strings.Contains(err.Error(), "answered more than") {
		t.Fatalf("said %v", err)
	}
}

func TestAVMThatDoesNotAnswerSaysWhatTheProgramSaid(t *testing.T) {
	t.Setenv("GUEST_TEST_BRIDGE", "/tmp/no-such-socket")
	client := NewClient(func(ctx context.Context) (net.Conn, error) { return Dial(ctx, os.Args[0]) })
	err := client.Stop(context.Background(), box)
	if err == nil || !strings.Contains(err.Error(), "the ticket's VM does not answer") || !strings.Contains(err.Error(), "no-such-socket") {
		t.Fatalf("said %v", err)
	}
}
