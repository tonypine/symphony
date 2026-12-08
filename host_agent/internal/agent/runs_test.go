package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"log"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// sandboxes is a fake sandbox driver: it keeps what it is asked and answers the state it holds.
type sandboxes struct {
	mu        sync.Mutex
	calls     []string
	created   []sandbox.Spec
	started   []sandbox.RunStart
	delivered []sandbox.ControlMessage
	state     sandbox.State
	failWith  error
	// startFails fails StartRunner only.
	startFails error
	// creating, when set, is told each Create, which then waits for release.
	creating chan string
	release  chan struct{}
}

func (s *sandboxes) record(call string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.calls = append(s.calls, call)
	return s.failWith
}

func (s *sandboxes) Create(_ context.Context, spec sandbox.Spec) (sandbox.Sandbox, error) {
	if s.creating != nil {
		s.creating <- spec.RunID
		<-s.release
	}
	s.mu.Lock()
	s.created = append(s.created, spec)
	s.mu.Unlock()
	return sandbox.Sandbox{Key: spec.SandboxKey()}, s.record("create " + spec.SandboxKey())
}

func (s *sandboxes) StartRunner(_ context.Context, box sandbox.Sandbox, start sandbox.RunStart) error {
	s.mu.Lock()
	s.started = append(s.started, start)
	s.mu.Unlock()
	if err := s.record("start " + box.Key); err != nil {
		return err
	}
	return s.startFails
}

func (s *sandboxes) Deliver(_ context.Context, box sandbox.Sandbox, message sandbox.ControlMessage) error {
	if err := s.record("deliver " + box.Key); err != nil {
		return err
	}
	s.mu.Lock()
	s.delivered = append(s.delivered, message)
	s.mu.Unlock()
	return nil
}

func (s *sandboxes) Stop(_ context.Context, box sandbox.Sandbox) error {
	return s.record("stop " + box.Key)
}

func (s *sandboxes) Remove(_ context.Context, box sandbox.Sandbox) error {
	return s.record("remove " + box.Key)
}

func (s *sandboxes) Health(_ context.Context, box sandbox.Sandbox) (sandbox.State, error) {
	_ = s.record("health " + box.Key)
	if s.state == "" {
		return sandbox.StateRunning, nil
	}
	return s.state, nil
}

// secrets is a fake /agent/secrets: every name has the value "<name>-value" but MISSING.
type secrets struct{ asked []string }

func (s *secrets) fetch(_ context.Context, runID, name string) (string, error) {
	s.asked = append(s.asked, runID+" "+name)
	if name == "MISSING" {
		return "", errors.New("GET /secrets: 404 not_found")
	}
	return name + "-value", nil
}

const runSpec = `{"run_id":"run-1","ticket":{"repo_key":"formbricks","issue_id":"SY-1"},"image":"run:abc","limits":{"cpus":2,"memory_mb":4096},"credentials":["CLAUDE_CODE_OAUTH_TOKEN"],"api_url":"https://symphony.tail.ts.net/api/v1/runs/run-1","manifest":{"toolchain":{"secrets":["DATABASE_URL"]}}}`

func command(t *testing.T, fields map[string]any) commands.Command {
	t.Helper()
	data, err := json.Marshal(fields)
	if err != nil {
		t.Fatal(err)
	}
	var c commands.Command
	_ = json.Unmarshal(data, &c)
	c.Data = data
	return c
}

func start(t *testing.T, runID, spec string) commands.Command {
	return command(t, map[string]any{"id": 1, "type": "run.start", "run_id": runID, "spec": json.RawMessage(spec), "run_token": "rt-value"})
}

func answer(t *testing.T, runID, questionID string) commands.Command {
	return command(t, map[string]any{"id": 2, "type": "answer", "run_id": runID, "question_id": questionID, "answer": map[string]any{"text": "yes", "option": nil, "label": "Yes"}})
}

func newRuns(t *testing.T, dir string) (*Runs, *sandboxes, *secrets, *bytes.Buffer) {
	t.Helper()
	driver, source := &sandboxes{}, &secrets{}
	var logs bytes.Buffer
	return &Runs{Sandboxes: driver, Secret: source.fetch, Dir: dir, Log: log.New(&logs, "", 0)}, driver, source, &logs
}

func TestRunStartCreatesTheSandboxAndStartsTheRunnerWithOnlyTheNamedCredentials(t *testing.T) {
	runs, driver, source, logs := newRuns(t, t.TempDir())
	ctx := context.Background()

	if err := runs.Handle(ctx, start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(driver.calls, []string{"create formbricks-SY-1", "start formbricks-SY-1"}) {
		t.Fatalf("calls %v", driver.calls)
	}
	if !reflect.DeepEqual(source.asked, []string{"run-1 CLAUDE_CODE_OAUTH_TOKEN", "run-1 DATABASE_URL"}) {
		t.Fatalf("secrets asked %v", source.asked)
	}
	started := driver.started[0]
	if string(started.Spec) != runSpec {
		t.Fatalf("spec %s", started.Spec)
	}
	want := map[string]string{
		"SYMPHONY_RUN_TOKEN":      "rt-value",
		"CLAUDE_CODE_OAUTH_TOKEN": "CLAUDE_CODE_OAUTH_TOKEN-value",
		"DATABASE_URL":            "DATABASE_URL-value",
	}
	if !reflect.DeepEqual(started.Env, want) {
		t.Fatalf("env %v", started.Env)
	}
	if runs.SlotsUsed() != 1 {
		t.Fatalf("slots used %d", runs.SlotsUsed())
	}
	if strings.Contains(logs.String(), "-value") {
		t.Fatalf("a credential is in the logs: %q", logs.String())
	}

	// The ticket's next run, once the first's runner is gone, uses the same sandbox and slot.
	driver.state = sandbox.StateIdle
	next := strings.Replace(runSpec, `"run_id":"run-1"`, `"run_id":"run-2"`, 1)
	if err := runs.Handle(ctx, start(t, "run-2", next)); err != nil {
		t.Fatal(err)
	}
	if runs.SlotsUsed() != 1 {
		t.Fatalf("slots used %d", runs.SlotsUsed())
	}
}

func TestAPullRequestsRunGetsASandboxOfItsOwnBesideTheTicketsAndRemoveFreesIt(t *testing.T) {
	runs, driver, _, _ := newRuns(t, t.TempDir())
	ctx := context.Background()
	pullRequestSpec := `{"run_id":"pr-formbricks-7-1","subject":{"type":"pull_request","repository":"acme/formbricks","number":7},"ticket":{"repo_key":"formbricks","issue_id":"pr:formbricks:7"},"image":"run:abc","limits":{"cpus":2,"memory_mb":4096}}`

	if err := runs.Handle(ctx, start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	// The ticket's runner is up: a pull request's run does not wait on it, in a sandbox of its own.
	if err := runs.Handle(ctx, start(t, "pr-formbricks-7-1", pullRequestSpec)); err != nil {
		t.Fatal(err)
	}
	if runs.SlotsUsed() != 2 {
		t.Fatalf("slots used %d", runs.SlotsUsed())
	}
	if err := runs.Handle(ctx, command(t, map[string]any{"id": 3, "type": "run.remove", "run_id": "pr-formbricks-7-1"})); err != nil {
		t.Fatal(err)
	}
	want := []string{"create formbricks-SY-1", "start formbricks-SY-1", "create run-pr-formbricks-7-1", "start run-pr-formbricks-7-1", "remove run-pr-formbricks-7-1"}
	if !reflect.DeepEqual(driver.calls, want) {
		t.Fatalf("calls %v", driver.calls)
	}
	if runs.SlotsUsed() != 1 {
		t.Fatalf("slots used %d", runs.SlotsUsed())
	}
}

func TestARunStartThatCannotRunIsRefused(t *testing.T) {
	cases := map[string]commands.Command{
		"no spec":        command(t, map[string]any{"id": 1, "type": "run.start", "run_id": "run-1", "run_token": "rt"}),
		"no run token":   command(t, map[string]any{"id": 1, "type": "run.start", "run_id": "run-1", "spec": json.RawMessage(runSpec)}),
		"another run":    start(t, "run-9", runSpec),
		"unsafe spec":    start(t, "run-1", strings.Replace(runSpec, `"formbricks"`, `"../x"`, 1)),
		"missing secret": start(t, "run-1", strings.Replace(runSpec, `"DATABASE_URL"`, `"MISSING"`, 1)),
	}
	for name, c := range cases {
		runs, driver, _, _ := newRuns(t, t.TempDir())
		if err := runs.Handle(context.Background(), c); !declined(err) {
			t.Errorf("%s: not declined: %v", name, err)
		}
		if len(driver.started) != 0 || runs.SlotsUsed() != 0 {
			t.Errorf("%s: started %v", name, driver.calls)
		}
	}

	// An image that cannot be pulled: declined, saying why, so Symphony ends the run.
	runs, driver, _, _ := newRuns(t, t.TempDir())
	driver.failWith = errors.New("docker: pull access denied for run:abc")
	if err := runs.Handle(context.Background(), start(t, "run-1", runSpec)); !declined(err) || !strings.Contains(err.Error(), "pull access denied") {
		t.Fatalf("err %v", err)
	}
	if got := runs.Reported(context.Background(), time.Now()); len(got) != 0 {
		t.Fatalf("a declined start is still reported: %v", got)
	}

	// One the agent's own stop cut short is refused, not declined: it comes again at its next start.
	runs, driver, _, _ = newRuns(t, t.TempDir())
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	driver.failWith = context.Canceled
	if err := runs.Handle(ctx, start(t, "run-1", runSpec)); err == nil || declined(err) {
		t.Fatalf("cut short: %v", err)
	}
}

func declined(err error) bool {
	var declined *commands.Declined
	return errors.As(err, &declined)
}

func TestARunWhoseStartIsBeingCarriedOutIsReportedStartingNeverGone(t *testing.T) {
	runs, driver, _, _ := newRuns(t, t.TempDir())
	driver.creating, driver.release = make(chan string), make(chan struct{})
	driver.state = sandbox.StateIdle
	ctx := context.Background()
	done := make(chan error)
	go func() { done <- runs.Handle(ctx, start(t, "run-1", runSpec)) }()

	// Its image is being pulled: the run is the host's, on its way.
	<-driver.creating
	later := time.Now().Add(RunnerStartGrace * 10)
	if got := runs.Reported(ctx, later); !sameRuns(got, []manifest.Run{{RunID: "run-1", Starting: true}}) {
		t.Fatalf("starting: %v", got)
	}
	close(driver.release)
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	// Started: reported as any started run is.
	if got := runs.Reported(ctx, later); !sameRuns(got, []manifest.Run{{RunID: "run-1", RunnerGone: true}}) {
		t.Fatalf("started: %v", got)
	}
}

func TestStopKeepsTheSandboxAndRemoveDeletesIt(t *testing.T) {
	dir := t.TempDir()
	runs, driver, _, _ := newRuns(t, dir)
	ctx := context.Background()
	_ = runs.Handle(ctx, start(t, "run-1", runSpec))

	// The agent restarted: what it knew of its runs is on disk.
	runs, driver, _, _ = newRuns(t, dir)
	if err := runs.Handle(ctx, command(t, map[string]any{"id": 3, "type": "run.stop", "run_id": "run-1"})); err != nil {
		t.Fatal(err)
	}
	if runs.SlotsUsed() != 1 {
		t.Fatalf("a stopped run's ticket keeps its slot: %d", runs.SlotsUsed())
	}
	if err := runs.Handle(ctx, command(t, map[string]any{"id": 4, "type": "run.remove", "run_id": "run-1"})); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(driver.calls, []string{"stop formbricks-SY-1", "remove formbricks-SY-1"}) {
		t.Fatalf("calls %v", driver.calls)
	}
	if runs.SlotsUsed() != 0 {
		t.Fatalf("slots used %d", runs.SlotsUsed())
	}

	// A run it does not know has nothing to stop or remove.
	driver.calls = nil
	for _, kind := range []string{"run.stop", "run.remove"} {
		if err := runs.Handle(ctx, command(t, map[string]any{"id": 5, "type": kind, "run_id": "run-1"})); err != nil {
			t.Fatalf("%s: %v", kind, err)
		}
	}
	if len(driver.calls) != 0 {
		t.Fatalf("calls %v", driver.calls)
	}
}

func TestAFailedStopOrRemoveIsRefused(t *testing.T) {
	runs, driver, _, _ := newRuns(t, t.TempDir())
	ctx := context.Background()
	_ = runs.Handle(ctx, start(t, "run-1", runSpec))
	driver.failWith = errors.New("docker: daemon gone")
	for _, kind := range []string{"run.stop", "run.remove"} {
		if err := runs.Handle(ctx, command(t, map[string]any{"id": 5, "type": kind, "run_id": "run-1"})); err == nil {
			t.Errorf("%s accepted", kind)
		}
	}
	if runs.SlotsUsed() != 1 {
		t.Fatalf("slots used %d", runs.SlotsUsed())
	}
}

func TestAnAnswerReachesTheRunnerOnce(t *testing.T) {
	runs, driver, _, _ := newRuns(t, t.TempDir())
	ctx := context.Background()
	_ = runs.Handle(ctx, start(t, "run-1", runSpec))

	if err := runs.Handle(ctx, answer(t, "run-1", "q-1")); err != nil {
		t.Fatal(err)
	}
	// Symphony sends it again under a new command id: it is not delivered twice.
	if err := runs.Handle(ctx, answer(t, "run-1", "q-1")); err != nil {
		t.Fatal(err)
	}
	if len(driver.delivered) != 1 {
		t.Fatalf("delivered %v", driver.delivered)
	}
	got, _ := json.Marshal(driver.delivered[0])
	if string(got) != `{"type":"answer","question_id":"q-1","answer":{"label":"Yes","option":null,"text":"yes"}}` {
		t.Fatalf("message %s", got)
	}
}

func TestAnAnswerNoRunnerCanTakeIsAckedAndOneThatFailsIsNot(t *testing.T) {
	ctx := context.Background()

	runs, driver, _, logs := newRuns(t, t.TempDir())
	if err := runs.Handle(ctx, answer(t, "run-unknown", "q-1")); err != nil {
		t.Fatalf("unknown run: %v", err)
	}
	if len(driver.calls) != 0 || !strings.Contains(logs.String(), "answer q-1 for run run-unknown dropped") {
		t.Fatalf("calls %v logs %q", driver.calls, logs.String())
	}

	for _, state := range []sandbox.State{sandbox.StateMissing, sandbox.StateIdle, sandbox.StateStopped} {
		runs, driver, _, _ = newRuns(t, t.TempDir())
		_ = runs.Handle(ctx, start(t, "run-1", runSpec))
		driver.state = state
		if err := runs.Handle(ctx, answer(t, "run-1", "q-1")); err != nil {
			t.Fatalf("%s: %v", state, err)
		}
		if len(driver.delivered) != 0 {
			t.Fatalf("%s: delivered", state)
		}
	}

	// An answer to a run the ticket has moved on from is dropped.
	runs, driver, _, _ = newRuns(t, t.TempDir())
	_ = runs.Handle(ctx, start(t, "run-1", runSpec))
	driver.state = sandbox.StateIdle
	_ = runs.Handle(ctx, start(t, "run-2", strings.Replace(runSpec, `"run_id":"run-1"`, `"run_id":"run-2"`, 1)))
	driver.state = sandbox.StateRunning
	if err := runs.Handle(ctx, answer(t, "run-1", "q-1")); err != nil || len(driver.delivered) != 0 {
		t.Fatalf("old run: %v %v", err, driver.delivered)
	}

	runs, driver, _, _ = newRuns(t, t.TempDir())
	_ = runs.Handle(ctx, start(t, "run-1", runSpec))
	driver.failWith = errors.New("connection refused")
	if err := runs.Handle(ctx, answer(t, "run-1", "q-1")); err == nil {
		t.Fatal("a failed delivery was accepted")
	}
	driver.failWith = nil
	if err := runs.Handle(ctx, answer(t, "run-1", "q-1")); err != nil || len(driver.delivered) != 1 {
		t.Fatalf("retry: %v %v", err, driver.delivered)
	}

	if err := runs.Handle(ctx, command(t, map[string]any{"id": 2, "type": "answer", "run_id": "run-1"})); err == nil {
		t.Fatal("an answer without a question was accepted")
	}
}

func steer(t *testing.T, runID, steerID string) commands.Command {
	return command(t, map[string]any{"id": 3, "type": "run.steer", "run_id": runID, "steer_id": steerID, "text": "Run the failing test first."})
}

func TestASteerReachesTheRunnerOnce(t *testing.T) {
	runs, driver, _, _ := newRuns(t, t.TempDir())
	ctx := context.Background()
	_ = runs.Handle(ctx, start(t, "run-1", runSpec))

	if err := runs.Handle(ctx, steer(t, "run-1", "steer-1")); err != nil {
		t.Fatal(err)
	}
	// Symphony sends it again under a new command id: it is not delivered twice.
	if err := runs.Handle(ctx, steer(t, "run-1", "steer-1")); err != nil {
		t.Fatal(err)
	}
	if len(driver.delivered) != 1 {
		t.Fatalf("delivered %v", driver.delivered)
	}
	got, _ := json.Marshal(driver.delivered[0])
	if string(got) != `{"type":"steer","text":"Run the failing test first."}` {
		t.Fatalf("message %s", got)
	}
}

func TestASteerNoRunnerCanTakeIsDeclinedSayingWhyAndOneThatFailsIsRefused(t *testing.T) {
	ctx := context.Background()
	declinedWith := func(err error) string {
		var declined *commands.Declined
		if !errors.As(err, &declined) {
			t.Fatalf("not declined: %v", err)
		}
		return declined.Reason
	}

	runs, driver, _, logs := newRuns(t, t.TempDir())
	if why := declinedWith(runs.Handle(ctx, steer(t, "run-unknown", "steer-1"))); why != "no runner of the run on this host" {
		t.Fatalf("unknown run: %q", why)
	}
	if len(driver.calls) != 0 || !strings.Contains(logs.String(), "steer steer-1 for run run-unknown declined") {
		t.Fatalf("calls %v logs %q", driver.calls, logs.String())
	}

	// A run its ticket moved on from is declined too.
	runs, driver, _, _ = newRuns(t, t.TempDir())
	_ = runs.Handle(ctx, start(t, "run-1", runSpec))
	driver.state = sandbox.StateIdle
	_ = runs.Handle(ctx, start(t, "run-2", secondRunSpec))
	driver.state = sandbox.StateRunning
	if why := declinedWith(runs.Handle(ctx, steer(t, "run-1", "steer-1"))); why != "no runner of the run on this host" || len(driver.delivered) != 0 {
		t.Fatalf("superseded: %q %v", why, driver.delivered)
	}

	runs, driver, _, _ = newRuns(t, t.TempDir())
	_ = runs.Handle(ctx, start(t, "run-1", runSpec))
	driver.state = sandbox.StateStopped
	if why := declinedWith(runs.Handle(ctx, steer(t, "run-1", "steer-1"))); why != "the run's sandbox is stopped" || len(driver.delivered) != 0 {
		t.Fatalf("stopped: %q %v", why, driver.delivered)
	}
	// A declined steer is not remembered as delivered: sent again once a runner is up, it reaches it.
	driver.state = sandbox.StateRunning
	if err := runs.Handle(ctx, steer(t, "run-1", "steer-1")); err != nil || len(driver.delivered) != 1 {
		t.Fatalf("again: %v %v", err, driver.delivered)
	}

	runs, driver, _, _ = newRuns(t, t.TempDir())
	_ = runs.Handle(ctx, start(t, "run-1", runSpec))
	driver.failWith = errors.New("connection refused")
	if err := runs.Handle(ctx, steer(t, "run-1", "steer-1")); err == nil {
		t.Fatal("a failed delivery was accepted")
	}
	driver.failWith = nil
	if err := runs.Handle(ctx, steer(t, "run-1", "steer-1")); err != nil || len(driver.delivered) != 1 {
		t.Fatalf("retry: %v %v", err, driver.delivered)
	}

	if err := runs.Handle(ctx, command(t, map[string]any{"id": 2, "type": "run.steer", "run_id": "run-1", "steer_id": "steer-2"})); err == nil {
		t.Fatal("a steer without a text was accepted")
	}
}

func TestACommandOfAnotherTypeOrWithoutADriverIsRefused(t *testing.T) {
	runs, _, _, _ := newRuns(t, t.TempDir())
	if err := runs.Handle(context.Background(), command(t, map[string]any{"id": 1, "type": "run.dance", "run_id": "run-1"})); err == nil {
		t.Fatal("accepted")
	}
	if err := runs.Handle(context.Background(), command(t, map[string]any{"id": 1, "type": "run.stop", "run_id": "run../x"})); err != nil {
		t.Fatalf("an unknown run's stop: %v", err)
	}
	runs.Sandboxes = nil
	err := runs.Handle(context.Background(), start(t, "run-1", runSpec))
	if err == nil || !strings.Contains(err.Error(), "this host has no sandbox driver") {
		t.Fatalf("err %v", err)
	}
}

func TestRestoreFindsTheSandboxesOfTheTicketsTheAgentHolds(t *testing.T) {
	dir := t.TempDir()
	runs, _, _, _ := newRuns(t, dir)
	ctx := context.Background()
	_ = runs.Handle(ctx, start(t, "run-1", runSpec))

	// The agent restarted: the sandbox's egress and its container are set up again from the spec.
	runs, driver, _, logs := newRuns(t, dir)
	runs.Restore(ctx)
	if !reflect.DeepEqual(driver.calls, []string{"create formbricks-SY-1"}) || driver.created[0].RunID != "run-1" {
		t.Fatalf("calls %v", driver.calls)
	}

	driver.calls = nil
	driver.failWith = errors.New("docker: daemon gone")
	runs.Restore(ctx)
	if !strings.Contains(logs.String(), "sandbox formbricks-SY-1 not restored: docker: daemon gone") {
		t.Fatalf("logs %q", logs.String())
	}

	driver.failWith = nil
	_ = runs.Handle(ctx, command(t, map[string]any{"id": 4, "type": "run.remove", "run_id": "run-1"}))
	driver.calls = nil
	runs.Restore(ctx)
	if len(driver.calls) != 0 {
		t.Fatalf("restored a removed sandbox: %v", driver.calls)
	}
	runs.Sandboxes = nil
	runs.Restore(ctx)
}

var secondRunSpec = strings.Replace(runSpec, `"run_id":"run-1"`, `"run_id":"run-2"`, 1)

func (s *sandboxes) count(prefix string) int {
	s.mu.Lock()
	defer s.mu.Unlock()
	n := 0
	for _, call := range s.calls {
		if strings.HasPrefix(call, prefix) {
			n++
		}
	}
	return n
}

func TestARunStartSentAgainStartsNoSecondRunner(t *testing.T) {
	runs, driver, _, _ := newRuns(t, t.TempDir())
	ctx := context.Background()
	if err := runs.Handle(ctx, start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	// The ack was lost and Symphony sends it again: the runner is up, the command is done.
	if err := runs.Handle(ctx, start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	// The runner has ended since: the run is not started a second time either.
	driver.state = sandbox.StateIdle
	if err := runs.Handle(ctx, start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	if driver.count("start ") != 1 || driver.count("create ") != 1 {
		t.Fatalf("calls %v", driver.calls)
	}

	// A start whose runner did not start is declined; sent again, it is tried again.
	runs, driver, _, _ = newRuns(t, t.TempDir())
	driver.startFails = errors.New("docker: exec failed")
	if err := runs.Handle(ctx, start(t, "run-1", runSpec)); !declined(err) {
		t.Fatalf("a failed start was not declined: %v", err)
	}
	driver.startFails = nil
	driver.state = sandbox.StateIdle
	if err := runs.Handle(ctx, start(t, "run-1", runSpec)); err != nil || driver.count("start ") != 2 {
		t.Fatalf("retry: %v %v", err, driver.calls)
	}
}

func TestANewRunWaitsWhileAnotherRunnerOfItsTicketIsUp(t *testing.T) {
	runs, driver, _, _ := newRuns(t, t.TempDir())
	ctx := context.Background()
	_ = runs.Handle(ctx, start(t, "run-1", runSpec))
	err := runs.Handle(ctx, start(t, "run-2", secondRunSpec))
	if !declined(err) || !strings.Contains(err.Error(), "run run-1 is still running in sandbox formbricks-SY-1") {
		t.Fatalf("err %v", err)
	}
	if driver.count("start ") != 1 {
		t.Fatalf("calls %v", driver.calls)
	}
	// Declined, Symphony ends run-2; a start that comes once the runner has ended starts.
	driver.state = sandbox.StateIdle
	if err := runs.Handle(ctx, start(t, "run-2", secondRunSpec)); err != nil || driver.count("start ") != 2 {
		t.Fatalf("run-2: %v %v", err, driver.calls)
	}
}

func TestAStopOrRemoveOfARunTheTicketMovedOnFromLeavesTheSandboxAlone(t *testing.T) {
	runs, driver, _, logs := newRuns(t, t.TempDir())
	ctx := context.Background()
	_ = runs.Handle(ctx, start(t, "run-1", runSpec))
	driver.state = sandbox.StateIdle
	_ = runs.Handle(ctx, start(t, "run-2", secondRunSpec))
	driver.state = sandbox.StateRunning

	// run-1's start sent again late is done: it started once.
	if err := runs.Handle(ctx, start(t, "run-1", runSpec)); err != nil || driver.count("start ") != 2 {
		t.Fatalf("late start: %v %v", err, driver.calls)
	}
	for _, kind := range []string{"run.stop", "run.remove"} {
		if err := runs.Handle(ctx, command(t, map[string]any{"id": 5, "type": kind, "run_id": "run-1"})); err != nil {
			t.Fatalf("%s: %v", kind, err)
		}
	}
	if driver.count("stop ") != 0 || driver.count("remove ") != 0 || runs.SlotsUsed() != 1 {
		t.Fatalf("calls %v slots %d", driver.calls, runs.SlotsUsed())
	}
	if !strings.Contains(logs.String(), "run.stop for run run-1: the sandbox's run is now run-2") {
		t.Fatalf("logs %q", logs.String())
	}
	// The old run is forgotten by its remove; the ticket's run is not.
	if _, ok := runs.sandboxOf("run-1"); ok {
		t.Fatal("run-1 is still known")
	}
	if err := runs.Handle(ctx, command(t, map[string]any{"id": 6, "type": "run.stop", "run_id": "run-2"})); err != nil || driver.count("stop ") != 1 {
		t.Fatalf("stop run-2: %v %v", err, driver.calls)
	}
	if err := runs.Handle(ctx, command(t, map[string]any{"id": 7, "type": "run.remove", "run_id": "run-2"})); err != nil || driver.count("remove ") != 1 || runs.SlotsUsed() != 0 {
		t.Fatalf("remove run-2: %v %v", err, driver.calls)
	}
}

func TestTheRunsReportedAreEachSandboxsStartedRunAndWhetherItsRunnerIsGonePastTheStartsGrace(t *testing.T) {
	dir := t.TempDir()
	runs, driver, _, _ := newRuns(t, dir)
	ctx := context.Background()
	pullRequestSpec := `{"run_id":"pr-formbricks-7-1","subject":{"type":"pull_request","repository":"acme/formbricks","number":7},"ticket":{"repo_key":"formbricks","issue_id":"pr:formbricks:7"},"image":"run:abc","limits":{"cpus":2,"memory_mb":4096}}`
	if got := runs.Reported(ctx, time.Now()); len(got) != 0 || got == nil {
		t.Fatalf("no run: %v", got)
	}
	for _, c := range []commands.Command{start(t, "run-1", runSpec), start(t, "pr-formbricks-7-1", pullRequestSpec)} {
		if err := runs.Handle(ctx, c); err != nil {
			t.Fatal(err)
		}
	}
	now := time.Now()
	// The ticket's runner was started long ago; the pull request's a moment ago.
	old := now.Add(-RunnerStartGrace - time.Second)
	if err := os.Chtimes(filepath.Join(dir, "started", "run-1"), old, old); err != nil {
		t.Fatal(err)
	}

	// Both runners answer: none is gone.
	want := []manifest.Run{{RunID: "run-1"}, {RunID: "pr-formbricks-7-1"}}
	if got := runs.Reported(ctx, now); !sameRuns(got, want) {
		t.Fatalf("running: %v", got)
	}
	// Neither answers: the ticket's runner is gone; the pull request's may still be binding its socket.
	driver.state = sandbox.StateIdle
	want = []manifest.Run{{RunID: "run-1", RunnerGone: true}, {RunID: "pr-formbricks-7-1"}}
	if got := runs.Reported(ctx, now); !sameRuns(got, want) {
		t.Fatalf("gone: %v", got)
	}
	// A sandbox whose run did not start lists nothing; a host with no driver neither.
	if err := os.Remove(filepath.Join(dir, "started", "run-1")); err != nil {
		t.Fatal(err)
	}
	if got := runs.Reported(ctx, now); !sameRuns(got, []manifest.Run{{RunID: "pr-formbricks-7-1"}}) {
		t.Fatalf("not started: %v", got)
	}
	if got := (&Runs{Dir: dir}).Reported(ctx, now); len(got) != 0 {
		t.Fatalf("no driver: %v", got)
	}
}

func sameRuns(got, want []manifest.Run) bool {
	sort.Slice(got, func(i, j int) bool { return got[i].RunID < got[j].RunID })
	sort.Slice(want, func(i, j int) bool { return want[i].RunID < want[j].RunID })
	return reflect.DeepEqual(got, want)
}
