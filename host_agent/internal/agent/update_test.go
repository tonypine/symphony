package agent

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/hostcommand"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/selfupdate"
	"github.com/tonypine/symphony/host_agent/internal/vmsession"
)

const newBuild = "the new build"

func sha(content string) string {
	sum := sha256.Sum256([]byte(content))
	return hex.EncodeToString(sum[:])
}

// updating is an agent whose program is a file of its own, with a fake Symphony serving newBuild
// as the agent's binary for this architecture, and the host's runs; exits keeps the codes it exited
// with.
func updating(t *testing.T) (*Agent, *Runs, *sandboxes, *[]int, *bytes.Buffer) {
	t.Helper()
	dir := t.TempDir()
	executable := filepath.Join(dir, "symphony-agent")
	if err := os.WriteFile(executable, []byte("the old build"), 0o755); err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/agent/binary/"+selfupdate.Arch() {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write([]byte(newBuild))
	}))
	t.Cleanup(server.Close)
	runs, driver, _, _ := newRuns(t, filepath.Join(dir, "runs"))
	var logs bytes.Buffer
	exits := &[]int{}
	a := &Agent{
		Executable: executable, Digest: sha("the old build"), Log: log.New(&logs, "", 0),
		Exit:   func(code int) { *exits = append(*exits, code) },
		client: channel.New(server.URL+"/agent", "agc_1.secret"), runs: runs,
	}
	return a, runs, driver, exits, &logs
}

func update(t *testing.T, arch, digest string) commands.Command {
	return command(t, map[string]any{"id": 7, "type": "agent.update", "arch": arch, "sha256": digest})
}

func program(t *testing.T, a *Agent) string {
	t.Helper()
	data, err := os.ReadFile(a.Executable)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

// sandboxOf puts a ticket's sandbox on the host, as a started run leaves it.
func sandboxOf(t *testing.T, runs *Runs, key string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Join(runs.Dir, "tickets", key), 0o755); err != nil {
		t.Fatal(err)
	}
}

// A person's command going on the host is not cut by an update: it is declined, and the host's runs
// are not held.
func TestAPersonsCommandHoldsTheUpdate(t *testing.T) {
	a := &Agent{Log: log.New(io.Discard, "", 0)}
	a.runs = &Runs{Dir: t.TempDir(), Log: a.Log}
	if err := a.holdForUpdate(context.Background(), nil); err != nil {
		t.Fatal(err)
	}
	if command := (commands.Command{Type: "host.command", Data: []byte(`{"session_id":"ssh_1","command":"true","time_limit_seconds":1}`)}); a.hostCommands.Start(context.Background(), command) == nil {
		t.Fatal("a command started while the agent updates itself")
	}
	a.releaseUpdateHold()
	blocked := make(chan struct{})
	a.hostCommands.Symphony, a.hostCommands.Log = claimWaits{blocked: blocked}, a.Log
	if err := a.hostCommands.Start(context.Background(), commands.Command{Data: []byte(`{"session_id":"ssh_1","command":"true","time_limit_seconds":1}`)}); err != nil {
		t.Fatal(err)
	}
	var declined *commands.Declined
	if err := a.holdForUpdate(context.Background(), nil); !errors.As(err, &declined) || a.runs.updating {
		t.Fatalf("hold = %v, runs held %v", err, a.runs.updating)
	}
	close(blocked)
	a.hostCommands.Wait()
	// A run that holds the update gives the commands back.
	a.runs.mu.Lock()
	err := a.holdForUpdate(context.Background(), nil)
	a.runs.mu.Unlock()
	if !errors.As(err, &declined) {
		t.Fatalf("hold = %v", err)
	}
	if err := a.hostCommands.HoldForUpdate(); err != nil {
		t.Fatal(err)
	}
}

// claimWaits is Symphony not answering a claim until blocked closes, then refusing it.
type claimWaits struct {
	hostcommand.Symphony
	blocked chan struct{}
}

func (c claimWaits) ClaimHostCommand(context.Context, string, string) error {
	<-c.blocked
	return &channel.RefusedError{Status: http.StatusNotFound, Code: "not_found"}
}

func TestAnIdleAgentSwapsItsProgramAndExitsOnceSymphonyHasTheAck(t *testing.T) {
	a, runs, driver, exits, logs := updating(t)
	// A sandbox kept with no runner in it does not hold the update.
	sandboxOf(t, runs, "formbricks-SY-1")
	driver.state = sandbox.StateIdle
	command := update(t, selfupdate.Arch(), sha(newBuild))
	if err := a.handleHostCommand(context.Background(), command); err != nil {
		t.Fatal(err)
	}
	if program(t, a) != newBuild {
		t.Fatal("the program was not swapped")
	}
	if len(*exits) != 0 {
		t.Fatal("the agent exited before Symphony had the ack")
	}
	// Until it exits, a run.start is refused: it comes again to the new build.
	if err := runs.Handle(context.Background(), start(t, "run-2", runSpec)); err == nil || declined(err) || !strings.Contains(err.Error(), "updating itself") {
		t.Fatalf("run.start = %v", err)
	}
	// The same update again changes nothing.
	if err := a.handleHostCommand(context.Background(), command); err != nil {
		t.Fatal(err)
	}
	a.restartAfterUpdate(command, nil)
	if len(*exits) != 1 || (*exits)[0] != selfupdate.ExitCode {
		t.Fatalf("exits = %v", *exits)
	}
	if !strings.Contains(logs.String(), "outcome=installed") {
		t.Fatalf("logs: %s", logs.String())
	}
}

func TestADownloadWhoseDigestIsNotTheOneSentIsDeclinedAndRunsGoOn(t *testing.T) {
	a, runs, _, exits, logs := updating(t)
	command := update(t, selfupdate.Arch(), sha("another build"))
	if err := a.handleHostCommand(context.Background(), command); !declined(err) || !strings.Contains(err.Error(), "SHA-256") {
		t.Fatalf("err = %v", err)
	}
	if program(t, a) != "the old build" || runs.updating {
		t.Fatal("a refused update changed the agent")
	}
	a.restartAfterUpdate(command, nil)
	if len(*exits) != 0 {
		t.Fatal("the agent exited with no update installed")
	}
	if !strings.Contains(logs.String(), "outcome=declined") {
		t.Fatalf("logs: %s", logs.String())
	}
}

func TestAnUpdateCutShortByTheAgentsStopIsRefused(t *testing.T) {
	a, runs, _, _, _ := updating(t)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := a.handleHostCommand(ctx, update(t, selfupdate.Arch(), sha(newBuild))); err == nil || declined(err) {
		t.Fatalf("err = %v", err)
	}
	if runs.updating {
		t.Fatal("the hold stayed")
	}
}

func TestAnAgentWithARunnerRunningRefusesTheUpdate(t *testing.T) {
	a, runs, driver, _, _ := updating(t)
	sandboxOf(t, runs, "formbricks-SY-1")
	driver.state = sandbox.StateRunning
	err := a.handleHostCommand(context.Background(), update(t, selfupdate.Arch(), sha(newBuild)))
	if !declined(err) || !strings.Contains(err.Error(), "a runner is running in sandbox formbricks-SY-1") {
		t.Fatalf("err = %v", err)
	}
	if program(t, a) != "the old build" || runs.updating {
		t.Fatal("a busy agent changed")
	}
}

// A runner that waits on a person's answer is paused, not running: Symphony names its run, and its
// sandbox does not hold the update. Another sandbox's running runner still does.
func TestARunnerWaitingOnAnAnswerDoesNotHoldTheUpdate(t *testing.T) {
	a, runs, driver, _, _ := updating(t)
	if err := runs.record("run-waiting", "formbricks-SY-1", []byte("{}")); err != nil {
		t.Fatal(err)
	}
	driver.state = sandbox.StateRunning
	waiting := command(t, map[string]any{"id": 7, "type": "agent.update", "arch": selfupdate.Arch(), "sha256": sha(newBuild), "waiting_runs": []string{"run-waiting"}})
	if err := runs.record("run-busy", "formbricks-SY-2", []byte("{}")); err != nil {
		t.Fatal(err)
	}
	if err := a.handleHostCommand(context.Background(), waiting); !declined(err) || !strings.Contains(err.Error(), "a runner is running in sandbox formbricks-SY-2") {
		t.Fatalf("err = %v", err)
	}
	if err := runs.forget("formbricks-SY-2"); err != nil {
		t.Fatal(err)
	}
	if err := a.handleHostCommand(context.Background(), waiting); err != nil {
		t.Fatal(err)
	}
	if program(t, a) != newBuild || !runs.updating {
		t.Fatal("the update was not installed past a waiting runner")
	}
}

// unreadable is a sandbox driver whose sandboxes' state cannot be read.
type unreadable struct{ *sandboxes }

func (unreadable) Health(context.Context, sandbox.Sandbox) (sandbox.State, error) {
	return "", errors.New("docker is not answering")
}

func TestASandboxWhoseStateIsUnknownHoldsTheUpdate(t *testing.T) {
	a, runs, driver, _, _ := updating(t)
	sandboxOf(t, runs, "formbricks-SY-1")
	runs.Sandboxes = unreadable{driver}
	if err := a.handleHostCommand(context.Background(), update(t, selfupdate.Arch(), sha(newBuild))); !declined(err) || !strings.Contains(err.Error(), "unknown") {
		t.Fatalf("err = %v", err)
	}
}

func TestARunStartingHoldsTheUpdate(t *testing.T) {
	a, runs, driver, _, _ := updating(t)
	driver.creating, driver.release = make(chan string), make(chan struct{})
	done := make(chan error)
	go func() { done <- runs.Handle(context.Background(), start(t, "run-1", runSpec)) }()
	<-driver.creating
	if err := a.handleHostCommand(context.Background(), update(t, selfupdate.Arch(), sha(newBuild))); !declined(err) || !strings.Contains(err.Error(), "run run-1 is starting") {
		t.Fatalf("err = %v", err)
	}
	close(driver.release)
	if err := <-done; err != nil {
		t.Fatal(err)
	}
}

func TestARunsCommandBeingCarriedOutHoldsTheUpdate(t *testing.T) {
	a, runs, _, _, _ := updating(t)
	runs.mu.Lock()
	defer runs.mu.Unlock()
	if err := a.handleHostCommand(context.Background(), update(t, selfupdate.Arch(), sha(newBuild))); !declined(err) || !strings.Contains(err.Error(), "carrying out a run's command") {
		t.Fatalf("err = %v", err)
	}
}

func TestAnUpdateItCannotCarryOutIsDeclined(t *testing.T) {
	a, _, _, _, _ := updating(t)
	ctx := context.Background()
	if err := a.handleHostCommand(ctx, update(t, "riscv64", sha(newBuild))); !declined(err) || !strings.Contains(err.Error(), "not riscv64") {
		t.Fatalf("another architecture: %v", err)
	}
	if err := a.handleHostCommand(ctx, command(t, map[string]any{"id": 7, "type": "agent.update"})); !declined(err) {
		t.Fatalf("no fields: %v", err)
	}
	if err := a.handleHostCommand(ctx, update(t, selfupdate.Arch(), a.Digest)); err != nil {
		t.Fatalf("the build it runs: %v", err)
	}
	a.Executable = ""
	if err := a.handleHostCommand(ctx, update(t, selfupdate.Arch(), sha(newBuild))); !declined(err) {
		t.Fatalf("no program: %v", err)
	}
}

func TestOnlyAnInstalledUpdateEndsTheAgent(t *testing.T) {
	a, _, _, exits, _ := updating(t)
	a.updateInstalled.Store(true)
	a.restartAfterUpdate(commands.Command{Type: "run.stop"}, nil)
	a.restartAfterUpdate(commands.Command{Type: commandAgentUpdate}, commands.Decline("busy"))
	if len(*exits) != 0 {
		t.Fatalf("exits = %v", *exits)
	}
}

func TestAMachineDeclinesTheUpdateWhileItsVMChanges(t *testing.T) {
	a, _, _, exits, _ := updating(t)
	a.machine.first.changing.Lock()
	err := a.HandleVM(context.Background(), update(t, selfupdate.Arch(), sha(newBuild)))
	if !declined(err) || !strings.Contains(err.Error(), "a change of the host VM is going") {
		t.Fatalf("err = %v", err)
	}
	a.machine.first.changing.Unlock()
	// Idle, it updates, and holds the VM unchanged until it exits.
	if err := a.HandleVM(context.Background(), update(t, selfupdate.Arch(), sha(newBuild))); err != nil {
		t.Fatal(err)
	}
	if program(t, a) != newBuild || a.machine.first.changing.TryLock() {
		t.Fatal("the machine did not update holding its VM")
	}
	a.restartAfterUpdate(update(t, selfupdate.Arch(), sha(newBuild)), nil)
	if len(*exits) != 1 {
		t.Fatalf("exits = %v", *exits)
	}
}

func TestAMachineReleasesItsVMWhenTheUpdateFails(t *testing.T) {
	a, _, _, _, _ := updating(t)
	if err := a.HandleVM(context.Background(), update(t, selfupdate.Arch(), sha("another build"))); !declined(err) {
		t.Fatalf("err = %v", err)
	}
	if !a.machine.first.changing.TryLock() {
		t.Fatal("the VM stayed held")
	}
}

func TestTheReportCarriesTheBuildAndTheTrialEndsOnceAReportWasTakenAndTheStreamHeard(t *testing.T) {
	a, _, _, _, logs := updating(t)
	if err := selfupdate.Install(context.Background(), a.Executable, sha(newBuild), func(_ context.Context, out io.Writer) error {
		_, err := out.Write([]byte(newBuild))
		return err
	}); err != nil {
		t.Fatal(err)
	}
	var report manifest.Report
	a.putBuild(&report)
	if report.AgentDigest != a.Digest || report.AgentArch != selfupdate.Arch() {
		t.Fatalf("report = %+v", report)
	}
	a.commitUpdate()
	if _, err := os.Stat(a.Executable + ".old"); err != nil {
		t.Fatal("not on trial: the commit removed the old program")
	}
	a.OnTrial = true
	a.reportTaken()
	if _, err := os.Stat(a.Executable + ".old"); err != nil {
		t.Fatal("a report alone ended the trial: the command stream was never heard")
	}
	a.commandStreamHeard()
	a.reportTaken()
	if _, err := os.Stat(a.Executable + ".old"); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("the trial did not end")
	}
	if strings.Count(logs.String(), "outcome=committed") != 1 {
		t.Fatalf("logs: %s", logs.String())
	}
	// An agent that did not read its program reports no build.
	var bare manifest.Report
	(&Agent{}).putBuild(&bare)
	if bare.AgentDigest != "" || bare.AgentArch != "" {
		t.Fatalf("bare = %+v", bare)
	}
}

func TestAnEndOfTrialThatFailsIsLogged(t *testing.T) {
	a, _, _, _, logs := updating(t)
	if err := os.Mkdir(a.Executable+".update", 0o755); err != nil {
		t.Fatal(err)
	}
	a.OnTrial = true
	a.commandStreamHeard()
	a.reportTaken()
	if !strings.Contains(logs.String(), "ending the new build's trial") {
		t.Fatalf("logs: %s", logs.String())
	}
}

func TestANewBuildWhoseTrialDidNotEndInTimeExitsToBeStartedAgain(t *testing.T) {
	a, _, _, exits, logs := updating(t)
	a.OnTrial, a.TrialTimeout = true, time.Millisecond
	a.reportTaken()
	a.watchTrial(context.Background())
	if fmt.Sprint(*exits) != fmt.Sprint([]int{selfupdate.ExitCode}) || !strings.Contains(logs.String(), "trial did not end within 1ms") {
		t.Fatalf("exits %v logs %s", *exits, logs.String())
	}

	ended, _, _, endedExits, _ := updating(t)
	ended.OnTrial, ended.TrialTimeout = true, time.Millisecond
	ended.reportTaken()
	ended.commandStreamHeard()
	ended.watchTrial(context.Background())
	if len(*endedExits) != 0 {
		t.Fatalf("an ended trial exited: %v", *endedExits)
	}

	stopped, _, _, stoppedExits, _ := updating(t)
	stopped.OnTrial = true
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	stopped.watchTrial(ctx)
	(&Agent{}).watchTrial(ctx)
	if len(*stoppedExits) != 0 {
		t.Fatalf("a stopped agent exited: %v", *stoppedExits)
	}
}

// sessionSymphony is Symphony's side of a person's session: no frame from the person, and the session's end kept.
type sessionSymphony struct{ ended chan channel.SessionOutput }

func (s sessionSymphony) SessionInput(ctx context.Context, _ string) (vmsession.InputStream, error) {
	return quietInput{ctx: ctx}, nil
}

func (s sessionSymphony) SendSessionOutput(_ context.Context, _ string, frames []channel.SessionOutput) error {
	for _, frame := range frames {
		if frame.Exit != nil {
			s.ended <- frame
		}
	}
	return nil
}

type quietInput struct{ ctx context.Context }

func (q quietInput) Next() (channel.SessionInput, error) {
	<-q.ctx.Done()
	return channel.SessionInput{}, q.ctx.Err()
}

func (quietInput) Close() error { return nil }

// quietShell is a shell that prints nothing and ends once hung up.
type quietShell struct {
	hungUp chan struct{}
	once   sync.Once
}

func (s *quietShell) Read([]byte) (int, error) {
	<-s.hungUp
	return 0, io.EOF
}

func (s *quietShell) Write(typed []byte) (int, error) { return len(typed), nil }
func (s *quietShell) Resize(int, int) error           { return nil }
func (s *quietShell) Hangup()                         { s.once.Do(func() { close(s.hungUp) }) }
func (s *quietShell) Wait() int {
	<-s.hungUp
	return 0
}

func TestAnUpdateWhoseInstallFailsLeavesThePersonsSessionOpenAndOneInstalledEndsIt(t *testing.T) {
	a, _, _, _, _ := updating(t)
	symphony := sessionSymphony{ended: make(chan channel.SessionOutput, 1)}
	a.vmSessions.Symphony, a.vmSessions.Log = symphony, a.Log
	a.vmSessions.Shell = func(context.Context, int, int) (vmsession.Terminal, error) {
		return &quietShell{hungUp: make(chan struct{})}, nil
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer func() {
		cancel()
		a.vmSessions.Wait()
	}()
	opening := commands.Command{Type: vmsession.Type, Data: []byte(`{"session_id":"s1","kind":"shell","cols":80,"rows":24}`)}
	if err := a.handleHostCommand(ctx, opening); err != nil {
		t.Fatal(err)
	}
	if err := a.handleHostCommand(ctx, update(t, selfupdate.Arch(), sha("another build"))); !declined(err) {
		t.Fatalf("err = %v", err)
	}
	select {
	case end := <-symphony.ended:
		t.Fatalf("an update that was not installed ended the session: %q", end.Cause)
	case <-time.After(100 * time.Millisecond):
	}
	if err := a.handleHostCommand(ctx, update(t, selfupdate.Arch(), sha(newBuild))); err != nil {
		t.Fatal(err)
	}
	select {
	case end := <-symphony.ended:
		if *end.Exit != vmsession.StatusLost || end.Cause != vmsession.UpdateCause {
			t.Fatalf("ended with %d, %q", *end.Exit, end.Cause)
		}
	default:
		t.Fatal("the installed update returned before the session's end was sent")
	}
}
