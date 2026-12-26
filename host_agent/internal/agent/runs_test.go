package agent

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/capacity"
	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/heavy"
	"github.com/tonypine/symphony/host_agent/internal/machine"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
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
	// keptImages is what each PruneImages was asked to keep.
	keptImages [][]string
	// platform is what the host's sandboxes run (testPlatform when empty); platformFails fails it.
	platform      string
	platformFails error
	// imageMissing: the host holds no run image, and each pull is kept in pulled with its
	// credential; pullFails fails it.
	imageMissing bool
	pulled       []string
	pullFails    error
	// pullProgress are the bytes done of 100 each pull tells as it goes.
	pullProgress []int64
}

func (s *sandboxes) Platform(context.Context) (string, error) {
	if s.platform == "" {
		return testPlatform, s.platformFails
	}
	return s.platform, s.platformFails
}

func (s *sandboxes) RunImages(context.Context) ([]string, error) {
	if s.imageMissing {
		return nil, nil
	}
	return []string{"run:abc"}, nil
}

func (s *sandboxes) HasImage(context.Context, string) (bool, error) { return !s.imageMissing, nil }

func (s *sandboxes) PullImage(ctx context.Context, image string, credential sandbox.RegistryCredential) error {
	for _, done := range s.pullProgress {
		sandbox.StepProgress(ctx, sandbox.StepPullImage, done, 100)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.pulled = append(s.pulled, image+" "+credential.Username+":"+credential.Token)
	return s.pullFails
}

func (s *sandboxes) PruneImages(_ context.Context, keep []string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.keptImages = append(s.keptImages, keep)
	return nil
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

// runnerTree is the runner tree of the specs; runnerTarball is its release, as Symphony serves it.
var runnerTree = strings.Repeat("a", 40)

const runSpec = `{"run_id":"run-1","ticket":{"repo_key":"formbricks","issue_id":"SY-1"},"image":"run:abc","runner_tree":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","claude_code_version":"2.1.337","limits":{"cpus":2,"memory_mb":4096},"credentials":["CLAUDE_CODE_OAUTH_TOKEN"],"api_url":"https://symphony.tail.ts.net/api/v1/runs/run-1","manifest":{"toolchain":{"secrets":["DATABASE_URL"]}}}`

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

// start is run.start of spec, naming the spec's runner tree with its tarball's digest for the
// host's platform.
func start(t *testing.T, runID, spec string) commands.Command {
	t.Helper()
	var named struct {
		RunnerTree        string `json:"runner_tree"`
		ClaudeCodeVersion string `json:"claude_code_version"`
	}
	_ = json.Unmarshal([]byte(spec), &named)
	runner := map[string]any{"tree": named.RunnerTree, "platform": testPlatform, "sha256": runnerDigest(t)}
	claudeCode := map[string]any{"version": named.ClaudeCodeVersion, "platform": testPlatform, "sha256": claudeCodeDigest}
	return command(t, map[string]any{"id": 1, "type": "run.start", "run_id": runID, "spec": json.RawMessage(spec), "run_token": "rt-value", "runner": runner, "claude_code": claudeCode})
}

// testPlatform is the platform the tests' runner cache is for.
const testPlatform = "linux-amd64"

// runnerTarball is a runner release's tarball: bin/symphony_runner and nothing else.
func runnerTarball(t *testing.T) []byte {
	t.Helper()
	var data bytes.Buffer
	zipped := gzip.NewWriter(&data)
	archive := tar.NewWriter(zipped)
	script := []byte("#!/bin/sh\n")
	_ = archive.WriteHeader(&tar.Header{Name: "./bin/symphony_runner", Mode: 0o755, Size: int64(len(script)), Typeflag: tar.TypeReg})
	_, _ = archive.Write(script)
	if err := archive.Close(); err != nil {
		t.Fatal(err)
	}
	if err := zipped.Close(); err != nil {
		t.Fatal(err)
	}
	return data.Bytes()
}

func runnerDigest(t *testing.T) string {
	sum := sha256.Sum256(runnerTarball(t))
	return hex.EncodeToString(sum[:])
}

// claudeCodeBinary is the tests' Claude Code: no test downloads the real one.
var claudeCodeBinary = []byte("#!/bin/sh\necho fake claude\n")

var claudeCodeDigest = func() string {
	sum := sha256.Sum256(claudeCodeBinary)
	return hex.EncodeToString(sum[:])
}()

// downloads is a fake GET /agent/runner and a fake of Anthropic's releases: it serves
// runnerTarball and claudeCodeBinary, fails Claude Code while failClaudeCode is set, and keeps what
// it was asked.
type downloads struct {
	t              *testing.T
	asked          []string
	failClaudeCode bool
}

func (d *downloads) claudeCode(_ context.Context, version, platform string, into io.Writer) error {
	d.asked = append(d.asked, "claude "+version+" "+platform)
	if d.failClaudeCode {
		return errors.New("GET claude: 503 Service Unavailable")
	}
	_, err := into.Write(claudeCodeBinary)
	return err
}

func (d *downloads) download(_ context.Context, tree, platform string, into io.Writer) error {
	d.asked = append(d.asked, tree+" "+platform)
	_, err := into.Write(runnerTarball(d.t))
	return err
}

func answer(t *testing.T, runID, questionID string) commands.Command {
	return command(t, map[string]any{"id": 2, "type": "answer", "run_id": runID, "question_id": questionID, "answer": map[string]any{"text": "yes", "option": nil, "label": "Yes"}})
}

func newRuns(t *testing.T, dir string) (*Runs, *sandboxes, *secrets, *bytes.Buffer) {
	t.Helper()
	driver, source := &sandboxes{}, &secrets{}
	var logs bytes.Buffer
	runners := &runnerrelease.Cache{Root: filepath.Join(dir, "runners")}
	fetch := &downloads{t: t}
	return &Runs{
		Sandboxes: driver, Runners: runners, DownloadRunner: fetch.download, DownloadClaudeCode: fetch.claudeCode,
		Secret: source.fetch, Dir: dir, Log: log.New(&logs, "", 0),
	}, driver, source, &logs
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
	if string(started.Spec) != runSpec || started.RunnerTree != runnerTree {
		t.Fatalf("spec %s, runner %q", started.Spec, started.RunnerTree)
	}
	if _, err := os.Stat(filepath.Join(runs.Runners.Folder(runnerTree), runnerrelease.Executable)); err != nil {
		t.Fatalf("the runner was not fetched: %v", err)
	}
	if _, err := os.Stat(filepath.Join(runs.Runners.Folder(runnerrelease.ClaudeCodeFolder("2.1.337")), runnerrelease.ClaudeCodeExecutable)); err != nil || started.ClaudeCodeVersion != "2.1.337" {
		t.Fatalf("Claude Code %q was not fetched: %v", started.ClaudeCodeVersion, err)
	}
	want := map[string]string{
		"SYMPHONY_RUN_TOKEN":      "rt-value",
		"CLAUDE_CODE_OAUTH_TOKEN": "CLAUDE_CODE_OAUTH_TOKEN-value",
		"DATABASE_URL":            "DATABASE_URL-value",
	}
	if !reflect.DeepEqual(started.Env, want) {
		t.Fatalf("env %v", started.Env)
	}
	if len(runs.SandboxKeys()) != 1 {
		t.Fatalf("sandboxes %v", runs.SandboxKeys())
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
	if len(runs.SandboxKeys()) != 1 {
		t.Fatalf("sandboxes %v", runs.SandboxKeys())
	}
}

func TestAPullRequestsRunGetsASandboxOfItsOwnBesideTheTicketsAndRemoveFreesIt(t *testing.T) {
	runs, driver, _, _ := newRuns(t, t.TempDir())
	ctx := context.Background()
	pullRequestSpec := `{"run_id":"pr-formbricks-7-1","subject":{"type":"pull_request","repository":"acme/formbricks","number":7},"ticket":{"repo_key":"formbricks","issue_id":"pr:formbricks:7"},"image":"run:abc","runner_tree":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","claude_code_version":"2.1.337","limits":{"cpus":2,"memory_mb":4096}}`

	if err := runs.Handle(ctx, start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	// The ticket's runner is up: a pull request's run does not wait on it, in a sandbox of its own.
	if err := runs.Handle(ctx, start(t, "pr-formbricks-7-1", pullRequestSpec)); err != nil {
		t.Fatal(err)
	}
	if len(runs.SandboxKeys()) != 2 {
		t.Fatalf("sandboxes %v", runs.SandboxKeys())
	}
	if err := runs.Handle(ctx, command(t, map[string]any{"id": 3, "type": "run.remove", "run_id": "pr-formbricks-7-1"})); err != nil {
		t.Fatal(err)
	}
	want := []string{"create formbricks-SY-1", "start formbricks-SY-1", "create run-pr-formbricks-7-1", "start run-pr-formbricks-7-1", "remove run-pr-formbricks-7-1"}
	if !reflect.DeepEqual(driver.calls, want) {
		t.Fatalf("calls %v", driver.calls)
	}
	if len(runs.SandboxKeys()) != 1 {
		t.Fatalf("sandboxes %v", runs.SandboxKeys())
	}
}

func TestARunStartThatCannotRunIsRefused(t *testing.T) {
	cases := map[string]commands.Command{
		"no spec":                    command(t, map[string]any{"id": 1, "type": "run.start", "run_id": "run-1", "run_token": "rt"}),
		"no run token":               command(t, map[string]any{"id": 1, "type": "run.start", "run_id": "run-1", "spec": json.RawMessage(runSpec)}),
		"another run":                start(t, "run-9", runSpec),
		"unsafe spec":                start(t, "run-1", strings.Replace(runSpec, `"formbricks"`, `"../x"`, 1)),
		"missing secret":             start(t, "run-1", strings.Replace(runSpec, `"DATABASE_URL"`, `"MISSING"`, 1)),
		"another runner":             command(t, map[string]any{"id": 1, "type": "run.start", "run_id": "run-1", "spec": json.RawMessage(runSpec), "run_token": "rt", "runner": map[string]any{"tree": strings.Repeat("b", 40)}}),
		"no digest":                  command(t, map[string]any{"id": 1, "type": "run.start", "run_id": "run-1", "spec": json.RawMessage(runSpec), "run_token": "rt", "runner": map[string]any{"tree": runnerTree, "platform": testPlatform}}),
		"wrong digest":               command(t, map[string]any{"id": 1, "type": "run.start", "run_id": "run-1", "spec": json.RawMessage(runSpec), "run_token": "rt", "runner": map[string]any{"tree": runnerTree, "platform": testPlatform, "sha256": strings.Repeat("0", 64)}}),
		"other platform":             command(t, map[string]any{"id": 1, "type": "run.start", "run_id": "run-1", "spec": json.RawMessage(runSpec), "run_token": "rt", "runner": map[string]any{"tree": runnerTree, "platform": "linux-arm64", "sha256": runnerDigest(t)}}),
		"another Claude Code":        withClaudeCode(t, map[string]any{"version": "0.0.1", "platform": testPlatform, "sha256": claudeCodeDigest}),
		"other Claude Code platform": withClaudeCode(t, map[string]any{"version": claudeCodeVersionOf(runSpec), "platform": "linux-arm64", "sha256": claudeCodeDigest}),
	}
	// Only a fault of the host is declined permanently: a runner for another platform than its
	// sandboxes run. A fault in one run's spec fails that run only, and a runner or a secret it could
	// not fetch may come next time.
	permanentCases := map[string]bool{"other platform": true, "other Claude Code platform": true}
	reasons := map[string]string{"other platform": "carries the runner for", "another Claude Code": "names Claude Code", "other Claude Code platform": "carries Claude Code for", "unsafe spec": "", "another run": "carries the spec of run"}
	// What fails after the runner's fetch keeps the checked release cached.
	runnerKept := map[string]bool{"missing secret": true, "another Claude Code": true, "other Claude Code platform": true}
	for name, c := range cases {
		runs, driver, _, _ := newRuns(t, t.TempDir())
		err := runs.Handle(context.Background(), c)
		if !declined(err) {
			t.Errorf("%s: not declined: %v", name, err)
		}
		if why, ok := reasons[name]; ok && (err == nil || !strings.Contains(err.Error(), why)) {
			t.Errorf("%s: declined for another reason: %v", name, err)
		}
		if declinedPermanently(err) != permanentCases[name] {
			t.Errorf("%s: permanent %v", name, declinedPermanently(err))
		}
		if len(driver.started) != 0 || len(runs.SandboxKeys()) != 0 {
			t.Errorf("%s: started %v", name, driver.calls)
		}
		if _, err := os.Stat(runs.Runners.Folder(runnerTree)); err == nil && !runnerKept[name] {
			t.Errorf("%s: a runner was kept", name)
		}
	}

	// A host with no runner cache cannot start a runner.
	runs, _, _, _ := newRuns(t, t.TempDir())
	runs.Runners = nil
	if err := runs.Handle(context.Background(), start(t, "run-1", runSpec)); !declinedPermanently(err) || !strings.Contains(err.Error(), "no runner cache") {
		t.Fatalf("no cache: %v", err)
	}

	// An image that cannot be pulled: declined, saying why, so Symphony ends the run.
	runs, driver, _, _ := newRuns(t, t.TempDir())
	driver.failWith = errors.New("docker: pull access denied for run:abc")
	if err := runs.Handle(context.Background(), start(t, "run-1", runSpec)); !declined(err) || declinedPermanently(err) || !strings.Contains(err.Error(), "pull access denied") {
		t.Fatalf("err %v", err)
	}
	if got := runs.Reported(context.Background(), time.Now()); len(got) != 0 {
		t.Fatalf("a declined start is still reported: %v", got)
	}

	// A runtime the host could not install: declined with the reason as the driver gave it.
	runs, driver, _, _ = newRuns(t, t.TempDir())
	driver.failWith = &sandbox.RuntimeError{Reason: "could not install node 24 for runs: mise ERROR no such version"}
	err := runs.Handle(context.Background(), start(t, "run-1", runSpec))
	var refusal *commands.Declined
	if !errors.As(err, &refusal) || refusal.Permanent || refusal.Reason != "could not install node 24 for runs: mise ERROR no such version" {
		t.Fatalf("runtime: %v", err)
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

// withClaudeCode is run.start of runSpec for run-1 with the right runner and claudeCode.
func withClaudeCode(t *testing.T, claudeCode map[string]any) commands.Command {
	t.Helper()
	runner := map[string]any{"tree": runnerTree, "platform": testPlatform, "sha256": runnerDigest(t)}
	return command(t, map[string]any{"id": 1, "type": "run.start", "run_id": "run-1", "spec": json.RawMessage(runSpec), "run_token": "rt", "runner": runner, "claude_code": claudeCode})
}

func claudeCodeVersionOf(spec string) string {
	var named struct {
		ClaudeCodeVersion string `json:"claude_code_version"`
	}
	_ = json.Unmarshal([]byte(spec), &named)
	return named.ClaudeCodeVersion
}

func declined(err error) bool {
	var declined *commands.Declined
	return errors.As(err, &declined)
}

func declinedPermanently(err error) bool {
	var declined *commands.Declined
	return errors.As(err, &declined) && declined.Permanent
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
	if keys, going := runs.SandboxKeys(), runs.SandboxesWithGoingRun(); len(keys) != 1 || len(going) != 0 {
		t.Fatalf("a stopped run's sandbox is kept and holds no place: sandboxes %v going %v", keys, going)
	}
	if err := runs.Handle(ctx, command(t, map[string]any{"id": 4, "type": "run.remove", "run_id": "run-1"})); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(driver.calls, []string{"stop formbricks-SY-1", "remove formbricks-SY-1"}) {
		t.Fatalf("calls %v", driver.calls)
	}
	if len(runs.SandboxKeys()) != 0 {
		t.Fatalf("sandboxes %v", runs.SandboxKeys())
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
	if len(runs.SandboxKeys()) != 1 {
		t.Fatalf("sandboxes %v", runs.SandboxKeys())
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

func TestAnAnswerNoRunnerWillTakeIsAckedAndOneNotYetTakenIsNot(t *testing.T) {
	ctx := context.Background()

	runs, driver, _, logs := newRuns(t, t.TempDir())
	if err := runs.Handle(ctx, answer(t, "run-unknown", "q-1")); err != nil {
		t.Fatalf("unknown run: %v", err)
	}
	if len(driver.calls) != 0 || !strings.Contains(logs.String(), "answer q-1 for run run-unknown dropped") {
		t.Fatalf("calls %v logs %q", driver.calls, logs.String())
	}

	// A sandbox that is gone: no runner will ever take it.
	runs, driver, _, _ = newRuns(t, t.TempDir())
	_ = runs.Handle(ctx, start(t, "run-1", runSpec))
	driver.state = sandbox.StateMissing
	if err := runs.Handle(ctx, answer(t, "run-1", "q-1")); err != nil || len(driver.delivered) != 0 {
		t.Fatalf("missing: %v %v", err, driver.delivered)
	}

	// A sandbox whose runner does not listen yet: refused, so Symphony keeps it, and delivered once it listens.
	for _, state := range []sandbox.State{sandbox.StateIdle, sandbox.StateStopped} {
		runs, driver, _, _ = newRuns(t, t.TempDir())
		_ = runs.Handle(ctx, start(t, "run-1", runSpec))
		driver.state = state
		if err := runs.Handle(ctx, answer(t, "run-1", "q-1")); err == nil || len(driver.delivered) != 0 {
			t.Fatalf("%s: %v %v", state, err, driver.delivered)
		}
		driver.state = sandbox.StateRunning
		if err := runs.Handle(ctx, answer(t, "run-1", "q-1")); err != nil || len(driver.delivered) != 1 {
			t.Fatalf("%s then running: %v %v", state, err, driver.delivered)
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

func TestAnAnswerTakenBackAndGivenAgainIsDeliveredAgain(t *testing.T) {
	runs, driver, _, _ := newRuns(t, t.TempDir())
	ctx := context.Background()
	_ = runs.Handle(ctx, start(t, "run-1", runSpec))

	first := command(t, map[string]any{"id": 2, "type": "answer", "run_id": "run-1", "question_id": "q-1", "delivery_id": "q-1:0", "answer": map[string]any{"text": "yes"}})
	again := command(t, map[string]any{"id": 3, "type": "answer", "run_id": "run-1", "question_id": "q-1", "delivery_id": "q-1:0", "answer": map[string]any{"text": "yes"}})
	undone := command(t, map[string]any{"id": 4, "type": "answer", "run_id": "run-1", "question_id": "q-1", "delivery_id": "q-1:1", "answer": map[string]any{"text": "no"}})
	for _, answer := range []commands.Command{first, again, undone} {
		if err := runs.Handle(ctx, answer); err != nil {
			t.Fatal(err)
		}
	}
	if len(driver.delivered) != 2 || driver.delivered[1].QuestionID != "q-1" || string(driver.delivered[1].Answer) != `{"text":"no"}` {
		t.Fatalf("delivered %v", driver.delivered)
	}
}

// Each answer retries on its own down the stream, so the first answer to a question, refused more
// times, can come after the one the person gave once they took it back: the runner keeps the newest.
func TestAnAnswerOlderThanOneDeliveredForItsQuestionIsDropped(t *testing.T) {
	runs, driver, _, logs := newRuns(t, t.TempDir())
	ctx := context.Background()
	_ = runs.Handle(ctx, start(t, "run-1", runSpec))

	changed := command(t, map[string]any{"id": 4, "type": "answer", "run_id": "run-1", "question_id": "q-1", "delivery_id": "q-1:1", "answer": map[string]any{"text": "no"}})
	first := command(t, map[string]any{"id": 2, "type": "answer", "run_id": "run-1", "question_id": "q-1", "answer": map[string]any{"text": "yes"}})
	other := command(t, map[string]any{"id": 5, "type": "answer", "run_id": "run-1", "question_id": "q-10", "answer": map[string]any{"text": "yes"}})
	for _, answer := range []commands.Command{changed, first, other} {
		if err := runs.Handle(ctx, answer); err != nil {
			t.Fatal(err)
		}
	}
	if len(driver.delivered) != 2 || string(driver.delivered[0].Answer) != `{"text":"no"}` || driver.delivered[1].QuestionID != "q-10" {
		t.Fatalf("delivered %v", driver.delivered)
	}
	if !strings.Contains(logs.String(), "answer q-1 for run run-1 dropped: a newer answer to its question reached the runner") {
		t.Fatalf("logs %q", logs.String())
	}
	if deliverySeq("q-1", "q-1:x") != -1 {
		t.Fatal("a delivery id with no number is ordered")
	}

	// The notice that the first answer was taken back sits between it and the answer given after.
	runs, driver, _, _ = newRuns(t, t.TempDir())
	_ = runs.Handle(ctx, start(t, "run-1", runSpec))
	back := command(t, map[string]any{"id": 6, "type": "answer", "run_id": "run-1", "question_id": "q-1", "delivery_id": "q-1:1:back", "answer": map[string]any{"taken_back": true}})
	for _, answer := range []commands.Command{back, first, changed} {
		if err := runs.Handle(ctx, answer); err != nil {
			t.Fatal(err)
		}
	}
	if len(driver.delivered) != 2 || string(driver.delivered[0].Answer) != `{"taken_back":true}` || string(driver.delivered[1].Answer) != `{"text":"no"}` {
		t.Fatalf("delivered %v", driver.delivered)
	}
}

func TestAQuestionEndedReachesTheRunnerWithWhy(t *testing.T) {
	ctx := context.Background()
	ended := func(runID string) commands.Command {
		return command(t, map[string]any{"id": 5, "type": "question.ended", "run_id": runID, "question_id": "q-1", "reason": "The ticket was cancelled."})
	}

	runs, driver, _, _ := newRuns(t, t.TempDir())
	_ = runs.Handle(ctx, start(t, "run-1", runSpec))
	if err := runs.Handle(ctx, ended("run-1")); err != nil {
		t.Fatal(err)
	}
	got, _ := json.Marshal(driver.delivered[0])
	if string(got) != `{"type":"question_ended","question_id":"q-1","text":"The ticket was cancelled."}` {
		t.Fatalf("message %s", got)
	}

	// No runner of the run, or a sandbox that is gone: nothing to do, accepted.
	if err := runs.Handle(ctx, ended("run-unknown")); err != nil {
		t.Fatal(err)
	}
	driver.state = sandbox.StateMissing
	if err := runs.Handle(ctx, ended("run-1")); err != nil || len(driver.delivered) != 1 {
		t.Fatalf("missing: %v %v", err, driver.delivered)
	}

	// A runner that does not listen yet, or a delivery that failed: refused, so Symphony sends it again.
	driver.state = sandbox.StateIdle
	if err := runs.Handle(ctx, ended("run-1")); err == nil {
		t.Fatal("an idle sandbox took it")
	}
	driver.state = sandbox.StateRunning
	driver.failWith = errors.New("connection refused")
	if err := runs.Handle(ctx, ended("run-1")); err == nil {
		t.Fatal("a failed delivery was accepted")
	}
	driver.failWith = nil

	if err := runs.Handle(ctx, command(t, map[string]any{"id": 6, "type": "question.ended", "run_id": "run-1"})); err == nil {
		t.Fatal("a question.ended without a question was accepted")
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

// The contract Symphony's tests hold to (test/support/fixtures/host_agent/steer_command.json): the
// failed step a steer answers reaches the runner with its text.
func TestTheContractsSteerReachesTheRunnerAsItsSocketLine(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "test", "support", "fixtures", "host_agent", "steer_command.json"))
	if err != nil {
		t.Fatal(err)
	}
	var contract struct {
		Command map[string]any `json:"steer_command"`
		Line    map[string]any `json:"steer_socket_line"`
	}
	if err := json.Unmarshal(raw, &contract); err != nil {
		t.Fatal(err)
	}
	runs, driver, _, _ := newRuns(t, t.TempDir())
	ctx := context.Background()
	_ = runs.Handle(ctx, start(t, "run-contract", strings.Replace(runSpec, `"run_id":"run-1"`, `"run_id":"run-contract"`, 1)))
	driver.state = sandbox.StateRunning
	if err := runs.Handle(ctx, command(t, contract.Command)); err != nil || len(driver.delivered) != 1 {
		t.Fatalf("%v, delivered %v", err, driver.delivered)
	}
	var got map[string]any
	line, _ := json.Marshal(driver.delivered[0])
	_ = json.Unmarshal(line, &got)
	if !reflect.DeepEqual(got, contract.Line) {
		t.Fatalf("wrote %s, want %v", line, contract.Line)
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

// doneAskedContext tells asked when its Done is first read: whoever holds it has come to wait on it.
type doneAskedContext struct {
	context.Context
	once  sync.Once
	asked chan struct{}
}

func (c *doneAskedContext) Done() <-chan struct{} {
	c.once.Do(func() { close(c.asked) })
	return c.Context.Done()
}

// The command stream is up before the restore begins: a run.start that came by then waits for the restore's end, and the
// restore does not set its sandbox up a second time.
func TestARunStartThatCameBeforeTheRestoreIsCarriedOutAfterIt(t *testing.T) {
	dir := t.TempDir()
	earlier, _, _, _ := newRuns(t, dir)
	_ = earlier.Handle(context.Background(), start(t, "run-1", runSpec))

	runs, driver, _, _ := newRuns(t, dir)
	runs.restored = make(chan struct{})
	command := start(t, "run-2", strings.NewReplacer(`"run_id":"run-1"`, `"run_id":"run-2"`, "SY-1", "SY-2").Replace(runSpec))
	ended, end := context.WithCancel(context.Background())
	end()
	// A start whose agent stops while it waits left nothing behind: it did nothing but wait.
	mustOnlyWait := func(when string) {
		t.Helper()
		if err := runs.Handle(ended, command); !errors.Is(err, context.Canceled) || !reflect.DeepEqual(runs.SandboxKeys(), []string{"formbricks-SY-1"}) {
			t.Fatalf("%s the restore: err %v, sandboxes %v", when, err, runs.SandboxKeys())
		}
		if err := runs.HoldForUpdate(context.Background(), nil); !declined(err) {
			t.Fatalf("an update went ahead %s the restore: %v", when, err)
		}
	}
	mustOnlyWait("before")

	driver.creating, driver.release = make(chan string), make(chan struct{})
	waiting := &doneAskedContext{Context: context.Background(), asked: make(chan struct{})}
	handled := make(chan error, 1)
	go func() { handled <- runs.Handle(waiting, command) }()
	<-waiting.asked
	go runs.Restore(context.Background())
	if first := <-driver.creating; first != "run-1" {
		t.Fatalf("%s was set up first", first)
	}
	mustOnlyWait("during")
	driver.release <- struct{}{}
	if next := <-driver.creating; next != "run-2" {
		t.Fatalf("%s was set up next", next)
	}
	driver.release <- struct{}{}
	if err := <-handled; err != nil {
		t.Fatal(err)
	}
	if want := []string{"create formbricks-SY-1", "create formbricks-SY-2", "start formbricks-SY-2"}; !reflect.DeepEqual(driver.calls, want) {
		t.Fatalf("calls %v", driver.calls)
	}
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
	if driver.count("stop ") != 0 || driver.count("remove ") != 0 || len(runs.SandboxKeys()) != 1 {
		t.Fatalf("calls %v sandboxes %v", driver.calls, runs.SandboxKeys())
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
	if err := runs.Handle(ctx, command(t, map[string]any{"id": 7, "type": "run.remove", "run_id": "run-2"})); err != nil || driver.count("remove ") != 1 || len(runs.SandboxKeys()) != 0 {
		t.Fatalf("remove run-2: %v %v", err, driver.calls)
	}
}

func TestTheRunsReportedAreEachSandboxsStartedRunAndWhetherItsRunnerIsGonePastTheStartsGrace(t *testing.T) {
	dir := t.TempDir()
	runs, driver, _, _ := newRuns(t, dir)
	ctx := context.Background()
	pullRequestSpec := `{"run_id":"pr-formbricks-7-1","subject":{"type":"pull_request","repository":"acme/formbricks","number":7},"ticket":{"repo_key":"formbricks","issue_id":"pr:formbricks:7"},"image":"run:abc","limits":{"cpus":2,"memory_mb":4096},"runner_tree":"` + runnerTree + `","claude_code_version":"2.1.337"}`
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

func TestARunStartedBeforeTheHostRestartedIsGoneAtOnceAndSaysTheHostRestarted(t *testing.T) {
	dir := t.TempDir()
	runs, driver, _, _ := newRuns(t, dir)
	boot := "boot-1"
	runs.BootID = func() string { return boot }
	ctx := context.Background()
	if err := runs.Handle(ctx, start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	// The same boot, whatever agent reads it: the runner goes on.
	if got := runs.Reported(ctx, time.Now()); !sameRuns(got, []manifest.Run{{RunID: "run-1"}}) {
		t.Fatalf("same boot: %+v", got)
	}

	// The power was cut: the agent of the next boot finds the sandbox stopped, and what its driver reads of how the
	// runner ended is that boot's, not the runner's.
	boot = "boot-2"
	driver.state = sandbox.StateIdle
	runs.Sandboxes = &endedDriver{sandboxes: driver, ends: map[string]sandbox.RunnerEnd{"formbricks-SY-1": {Status: "exit status 255"}}}
	got, places, _ := runs.ReportedWithPlaces(ctx, time.Now())
	if want := []manifest.Run{{RunID: "run-1", RunnerGone: true, HostRestarted: true}}; !sameRuns(got, want) || places != 0 {
		t.Fatalf("restarted: %+v, %d places", got, places)
	}

	// A mark that names no boot (an agent from before it did), and a system that names none, say nothing of a restart.
	runs.Sandboxes = driver
	boot = ""
	if got := runs.Reported(ctx, time.Now()); !sameRuns(got, []manifest.Run{{RunID: "run-1"}}) {
		t.Fatalf("no boot named: %+v", got)
	}
	boot = "boot-2"
	if err := os.WriteFile(filepath.Join(dir, "started", "run-1"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if got := runs.Reported(ctx, time.Now()); !sameRuns(got, []manifest.Run{{RunID: "run-1"}}) {
		t.Fatalf("no boot in the mark: %+v", got)
	}
}

// endedDriver is a driver that saw its sandboxes' runners end (sandbox.RunnerEnds).
type endedDriver struct {
	*sandboxes
	ends map[string]sandbox.RunnerEnd
}

func (d *endedDriver) RunnerEnd(box sandbox.Sandbox) (sandbox.RunnerEnd, bool) {
	end, ended := d.ends[box.Key]
	return end, ended
}

func TestARunWhoseRunnerTheDriverSawEndIsGoneAtOnceAndSaysHowItEnded(t *testing.T) {
	dir := t.TempDir()
	runs, driver, _, _ := newRuns(t, dir)
	ctx := context.Background()
	if err := runs.Handle(ctx, start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	ended := &endedDriver{sandboxes: driver, ends: map[string]sandbox.RunnerEnd{}}
	runs.Sandboxes = ended
	// Inside the start's grace, its runner not answering yet: not gone.
	driver.state = sandbox.StateIdle
	if got := runs.Reported(ctx, time.Now()); !sameRuns(got, []manifest.Run{{RunID: "run-1"}}) {
		t.Fatalf("starting up: %v", got)
	}
	// The driver saw it end: gone now, with its exit status and the end of what it printed.
	ended.ends["formbricks-SY-1"] = sandbox.RunnerEnd{Status: "exit status 1", Output: "default CA trust store not available"}
	want := []manifest.Run{{RunID: "run-1", RunnerGone: true, RunnerEnd: &manifest.RunnerEnd{Status: "exit status 1", Output: "default CA trust store not available"}}}
	if got := runs.Reported(ctx, time.Now()); !sameRuns(got, want) {
		t.Fatalf("ended: %+v", got)
	}
}

// killingDriver is a driver whose sandboxes' processes were killed for their memory (sandbox.MemoryKills).
type killingDriver struct {
	*sandboxes
	stop sandbox.MemoryStop
}

func (d *killingDriver) StoppedForMemory(context.Context, sandbox.Sandbox) (sandbox.MemoryStop, bool) {
	return d.stop, d.stop.UsedMB > 0
}

func TestARunWhoseRunnerIsGoneSaysItsSandboxRanOutOfMemory(t *testing.T) {
	runs, driver, _, _ := newRuns(t, t.TempDir())
	ctx := context.Background()
	if err := runs.Handle(ctx, start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	runs.Sandboxes = &killingDriver{sandboxes: driver, stop: sandbox.MemoryStop{UsedMB: 4096, GuaranteedMB: 2048}}
	// A build that was killed leaves a runner that still runs: the step says it, not the host.
	driver.state = sandbox.StateRunning
	later := time.Now().Add(RunnerStartGrace)
	if got := runs.Reported(ctx, later); !sameRuns(got, []manifest.Run{{RunID: "run-1"}}) {
		t.Fatalf("running: %+v", got)
	}
	driver.state = sandbox.StateIdle
	if got := runs.Reported(ctx, later); !sameRuns(got, []manifest.Run{{RunID: "run-1", RunnerGone: true, OutOfMemoryMB: 4096, GuaranteedMemoryMB: 2048}}) {
		t.Fatalf("gone: %+v", got)
	}
}

// sameRuns says whether got are the runs want, their setup steps aside (setupsteps_test.go).
func sameRuns(got, want []manifest.Run) bool {
	for index := range got {
		got[index].SetupSteps = nil
	}
	sort.Slice(got, func(i, j int) bool { return got[i].RunID < got[j].RunID })
	sort.Slice(want, func(i, j int) bool { return want[i].RunID < want[j].RunID })
	return reflect.DeepEqual(got, want)
}

func TestAStartedRunKeepsOnlyTheRunnerTreesAndImagesOfTheSandboxesLatestRuns(t *testing.T) {
	runs, driver, _, _ := newRuns(t, t.TempDir())
	ctx := context.Background()
	otherTree := strings.Repeat("b", 40)
	pullRequestSpec := `{"run_id":"pr-formbricks-7-1","subject":{"type":"pull_request"},"ticket":{"repo_key":"formbricks","issue_id":"pr:formbricks:7"},"image":"run:def","runner_tree":"` + otherTree + `","claude_code_version":"2.1.300","limits":{"cpus":2,"memory_mb":4096}}`

	if err := runs.Handle(ctx, start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	if err := runs.Handle(ctx, start(t, "pr-formbricks-7-1", pullRequestSpec)); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{runnerTree, otherTree, runnerrelease.ClaudeCodeFolder("2.1.337"), runnerrelease.ClaudeCodeFolder("2.1.300")} {
		if _, err := os.Stat(runs.Runners.Folder(name)); err != nil {
			t.Fatalf("%s is not kept: %v", name, err)
		}
	}
	if got := driver.keptImages[len(driver.keptImages)-1]; !reflect.DeepEqual(sorted(got), []string{"run:abc", "run:def"}) {
		t.Fatalf("images kept %v", got)
	}

	// The pull request's sandbox is gone: the ticket's next run keeps its own tree and image only.
	if err := runs.Handle(ctx, command(t, map[string]any{"id": 3, "type": "run.remove", "run_id": "pr-formbricks-7-1"})); err != nil {
		t.Fatal(err)
	}
	driver.state = sandbox.StateIdle
	if err := runs.Handle(ctx, start(t, "run-2", secondRunSpec)); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{otherTree, runnerrelease.ClaudeCodeFolder("2.1.300")} {
		if _, err := os.Stat(runs.Runners.Folder(name)); !os.IsNotExist(err) {
			t.Fatalf("%s is still kept: %v", name, err)
		}
	}
	if _, err := os.Stat(runs.Runners.Folder(runnerrelease.ClaudeCodeFolder("2.1.337"))); err != nil {
		t.Fatalf("the Claude Code of the ticket's run is gone: %v", err)
	}
	if _, err := os.Stat(runs.Runners.Folder(runnerTree)); err != nil {
		t.Fatalf("runner %s is gone: %v", runnerTree, err)
	}
	if got := driver.keptImages[len(driver.keptImages)-1]; !reflect.DeepEqual(got, []string{"run:abc"}) {
		t.Fatalf("images kept %v", got)
	}
}

func TestARunWhoseClaudeCodeTheHostCannotFetchIsDeclinedAndThePinnedOneIsKept(t *testing.T) {
	runs, driver, _, logs := newRuns(t, t.TempDir())
	fetch := &downloads{t: t, failClaudeCode: true}
	runs.DownloadRunner, runs.DownloadClaudeCode = fetch.download, fetch.claudeCode
	ctx := context.Background()

	if err := runs.Handle(ctx, start(t, "run-1", runSpec)); !declined(err) || !strings.Contains(err.Error(), "downloading Claude Code 2.1.337 for linux-amd64: GET claude: 503") {
		t.Fatalf("err %v", err)
	}
	if len(driver.started) != 0 || !strings.Contains(logs.String(), "declined") {
		t.Fatalf("started %d", len(driver.started))
	}

	// A run.start whose Claude Code is not its spec's, or not for this host, is declined.
	command := start(t, "run-1", runSpec)
	for name, data := range map[string]string{
		"another version":  strings.Replace(string(command.Data), `"version":"2.1.337"`, `"version":"2.1.300"`, 1),
		"another platform": strings.Replace(string(command.Data), `"platform":"linux-amd64","sha256":"`+claudeCodeDigest, `"platform":"linux-arm64","sha256":"`+claudeCodeDigest, 1),
	} {
		other := command
		other.Data = []byte(data)
		if err := runs.Handle(ctx, other); !declined(err) || !strings.Contains(err.Error(), "Claude Code") {
			t.Errorf("%s: %v", name, err)
		}
	}

	// The Claude Code Symphony pins is kept, though no sandbox's run names it yet.
	fetch.failClaudeCode = false
	pinned := runs.Runners.Folder(runnerrelease.ClaudeCodeFolder("2.1.400"))
	if err := os.MkdirAll(pinned, 0o755); err != nil {
		t.Fatal(err)
	}
	runs.PinnedClaudeCode = func() string { return runnerrelease.ClaudeCodeFolder("2.1.400") }
	if err := runs.Handle(ctx, start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(pinned); err != nil {
		t.Fatalf("the pinned Claude Code was pruned: %v", err)
	}
	runs.PinnedClaudeCode = func() string { return "" }
	runs.prune(ctx)
	if _, err := os.Stat(pinned); !os.IsNotExist(err) {
		t.Fatalf("an unpinned, unused Claude Code was kept: %v", err)
	}
}

func sorted(values []string) []string {
	values = append([]string(nil), values...)
	sort.Strings(values)
	return values
}

func TestRunStartPullsAnImageTheHostLacksWithTheCredentialSymphonyHandsOverForTheRun(t *testing.T) {
	runs, driver, _, logs := newRuns(t, t.TempDir())
	driver.imageMissing = true
	var asked []string
	runs.PullCredential = func(_ context.Context, runID string) (sandbox.RegistryCredential, error) {
		asked = append(asked, runID)
		return sandbox.RegistryCredential{Username: "puller", Token: "fake-pull-token"}, nil
	}
	if err := runs.Handle(context.Background(), start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(asked, []string{"run-1"}) || !reflect.DeepEqual(driver.pulled, []string{"run:abc puller:fake-pull-token"}) {
		t.Fatalf("asked %v, pulled %v", asked, driver.pulled)
	}
	if len(driver.started) != 1 {
		t.Fatalf("calls %v", driver.calls)
	}
	if strings.Contains(logs.String(), "fake-pull-token") {
		t.Fatalf("the token is in the logs: %q", logs.String())
	}
}

func TestARefusedPullCredentialIsToldToSymphonyAndTheStartDeclined(t *testing.T) {
	runs, driver, _, _ := newRuns(t, t.TempDir())
	driver.imageMissing = true
	driver.pullFails = fmt.Errorf("pulling run:abc: %w: unauthorized", sandbox.ErrPullRefused)
	runs.PullCredential = func(context.Context, string) (sandbox.RegistryCredential, error) {
		return sandbox.RegistryCredential{Username: "u", Token: "fake", SetAt: "2026-12-08T09:00:00Z"}, nil
	}
	var told []string
	runs.PullRefused = func(_ context.Context, runID, setAt string) error {
		told = append(told, runID+" "+setAt)
		return errors.New("Symphony is down")
	}
	// Symphony holds the runs that need a pull on the refusal it was told of: the decline is not permanent.
	err := runs.Handle(context.Background(), start(t, "run-1", runSpec))
	if !declined(err) || declinedPermanently(err) || !strings.Contains(err.Error(), "unauthorized") {
		t.Fatalf("err %v", err)
	}
	if !reflect.DeepEqual(told, []string{"run-1 2026-12-08T09:00:00Z"}) {
		t.Fatalf("told %v", told)
	}

	// Another failure of the pull is no refusal of the credential.
	told = nil
	driver.pullFails = errors.New("pulling run:abc: no space left on device")
	if err := runs.Handle(context.Background(), start(t, "run-2", strings.Replace(runSpec, `"run_id":"run-1"`, `"run_id":"run-2"`, 1))); !declined(err) || declinedPermanently(err) || len(told) != 0 {
		t.Fatalf("err %v, told %v", err, told)
	}
}

func TestRunStartOnAnImageTheHostHoldsAsksNoCredential(t *testing.T) {
	runs, driver, _, _ := newRuns(t, t.TempDir())
	runs.PullCredential = func(context.Context, string) (sandbox.RegistryCredential, error) {
		t.Fatal("a credential was asked for an image the host holds")
		return sandbox.RegistryCredential{}, nil
	}
	if err := runs.Handle(context.Background(), start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	if len(driver.pulled) != 0 || len(driver.started) != 1 {
		t.Fatalf("pulled %v, calls %v", driver.pulled, driver.calls)
	}
}

func TestRunStartThatCannotGetItsImageOrPlatformIsDeclined(t *testing.T) {
	for name, c := range map[string]struct {
		arrange func(*Runs, *sandboxes)
		want    string
	}{
		"no credential source": {func(r *Runs, d *sandboxes) { d.imageMissing = true }, "no way to fetch the image pull credential"},
		"credential refused": {func(r *Runs, d *sandboxes) {
			d.imageMissing = true
			r.PullCredential = func(context.Context, string) (sandbox.RegistryCredential, error) {
				return sandbox.RegistryCredential{}, errors.New("404 no_pull_credential")
			}
		}, "the image pull credential: 404 no_pull_credential"},
		"pull fails": {func(r *Runs, d *sandboxes) {
			d.imageMissing = true
			d.pullFails = errors.New("pulling run:abc: denied")
			r.PullCredential = func(context.Context, string) (sandbox.RegistryCredential, error) {
				return sandbox.RegistryCredential{Username: "u", Token: "fake"}, nil
			}
		}, "denied"},
		"platform unknown": {func(r *Runs, d *sandboxes) { d.platformFails = errors.New("the Docker daemon's architecture: down") }, "down"},
	} {
		t.Run(name, func(t *testing.T) {
			runs, driver, _, _ := newRuns(t, t.TempDir())
			c.arrange(runs, driver)
			err := runs.Handle(context.Background(), start(t, "run-1", runSpec))
			if !declined(err) || !strings.Contains(err.Error(), c.want) {
				t.Fatalf("err %v, want %q", err, c.want)
			}
			if len(driver.started) != 0 {
				t.Fatalf("started %v", driver.calls)
			}
		})
	}
}

func TestHostPlatformIsTheAgentsOwnWhenTheDriverKnowsNone(t *testing.T) {
	platform, err := HostPlatform(context.Background(), plainDriver{})
	if err != nil || platform != runnerrelease.Platform() {
		t.Fatalf("platform %q %v", platform, err)
	}
}

// plainDriver is a driver that reports no platform and pulls no image.
type plainDriver struct{ sandbox.Driver }

// The contract Symphony's tests hold to (test/support/fixtures/host_agent/question_commands.json):
// the answer and question.ended commands Symphony sends become the socket lines the runner reads.
func TestTheContractsAnswerAndQuestionEndReachTheRunnerAsItsSocketLines(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "test", "support", "fixtures", "host_agent", "question_commands.json"))
	if err != nil {
		t.Fatal(err)
	}
	var contract map[string]json.RawMessage
	if err := json.Unmarshal(raw, &contract); err != nil {
		t.Fatal(err)
	}
	decode := func(name string) commands.Command {
		var c commands.Command
		if err := json.Unmarshal(contract[name], &c); err != nil {
			t.Fatal(err)
		}
		c.Data = contract[name]
		return c
	}
	same := func(got sandbox.ControlMessage, name string) {
		t.Helper()
		var gotFields, wantFields any
		line, _ := json.Marshal(got)
		_ = json.Unmarshal(line, &gotFields)
		_ = json.Unmarshal(contract[name], &wantFields)
		if !reflect.DeepEqual(gotFields, wantFields) {
			t.Fatalf("%s: wrote %s, want %s", name, line, contract[name])
		}
	}

	ctx := context.Background()
	runs, driver, _, _ := newRuns(t, t.TempDir())
	_ = runs.Handle(ctx, start(t, "run-contract", strings.Replace(runSpec, `"run_id":"run-1"`, `"run_id":"run-contract"`, 1)))
	driver.state = sandbox.StateRunning
	if err := runs.Handle(ctx, decode("answer_command")); err != nil {
		t.Fatal(err)
	}
	if err := runs.Handle(ctx, decode("question_ended_command")); err != nil {
		t.Fatal(err)
	}
	if len(driver.delivered) != 2 {
		t.Fatalf("delivered %v", driver.delivered)
	}
	same(driver.delivered[0], "answer_socket_line")
	same(driver.delivered[1], "question_ended_socket_line")
}

// The limits a person set on the host hold from the run that brings them: a start is declined as full while the other
// tickets' going runs take every place, and one whose own ticket has the only going run goes on.
func TestARunPastTheHostsLimitsIsDeclinedFull(t *testing.T) {
	runs, driver, _, _ := newRuns(t, t.TempDir())
	ctx := context.Background()
	other := strings.ReplaceAll(strings.ReplaceAll(runSpec, "SY-1", "SY-2"), "run-1", "run-2")

	if err := runs.Handle(ctx, start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	runs.SetLimits(&capacity.Limits{Places: 2, Tickets: 2, GitHubJobs: 1, KeptForGitHub: 1})
	err := runs.Handle(ctx, start(t, "run-2", other))
	var declined *commands.Declined
	if !errors.As(err, &declined) || declined.Code != commands.DeclinedFull || declined.Permanent || declined.Reason != "the host has no place left: a run is going for 1 other tickets, of the 1 it takes" {
		t.Fatalf("err %v", err)
	}
	if keys := runs.SandboxKeys(); !reflect.DeepEqual(keys, []string{"formbricks-SY-1"}) {
		t.Fatalf("sandboxes %v", keys)
	}

	// The ticket whose run is the one going is never counted against itself.
	driver.state = sandbox.StateIdle
	if err := runs.Handle(ctx, start(t, "run-3", strings.ReplaceAll(runSpec, "run-1", "run-3"))); err != nil {
		t.Fatalf("a ticket with its sandbox here: %v", err)
	}

	raised := start(t, "run-2", other)
	var fields map[string]any
	if err := json.Unmarshal(raised.Data, &fields); err != nil {
		t.Fatal(err)
	}
	fields["vm_limits"] = map[string]any{"places": 3, "tickets": 2, "kept_for_github": 1}
	if err := runs.Handle(ctx, command(t, fields)); err != nil {
		t.Fatalf("with the limits the run brings: %v", err)
	}
}

// A place is held by a run that is going, never by a sandbox's folder: a host whose every place was taken has one free
// as soon as a run is stopped, its sandbox kept, and a kept sandbox's own ticket asks for a place like any other.
func TestASandboxKeptWithNoRunGoingHoldsNoPlace(t *testing.T) {
	runs, driver, _, _ := newRuns(t, t.TempDir())
	ctx := context.Background()
	told := 0
	runs.Changed = func() { told++ }
	specOf := func(ticket, runID string) string {
		return strings.ReplaceAll(strings.ReplaceAll(runSpec, "SY-1", ticket), "run-1", runID)
	}
	runs.SetLimits(&capacity.Limits{Places: 1, Tickets: 1})
	if err := runs.Handle(ctx, start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	if _, places, _ := runs.ReportedWithPlaces(ctx, time.Now()); places != 1 {
		t.Fatalf("places of a going run: %d", places)
	}
	told = 0
	if err := runs.Handle(ctx, command(t, map[string]any{"id": 2, "type": "run.stop", "run_id": "run-1"})); err != nil {
		t.Fatal(err)
	}
	if told != 1 {
		t.Fatalf("a stop is reported at once: told %d", told)
	}
	// Stopped inside the start's grace: its runner is read at once, and is gone.
	driver.state = sandbox.StateIdle
	reported, places, _ := runs.ReportedWithPlaces(ctx, time.Now())
	if !sameRuns(reported, []manifest.Run{{RunID: "run-1", RunnerGone: true}}) || places != 0 {
		t.Fatalf("after the stop: %v, places %d", reported, places)
	}
	driver.state = ""

	// The kept sandbox is still there, and another ticket starts on the host's one place.
	if err := runs.Handle(ctx, start(t, "run-2", specOf("SY-2", "run-2"))); err != nil {
		t.Fatalf("a start beside a kept sandbox: %v", err)
	}
	if keys, going := runs.SandboxKeys(), runs.SandboxesWithGoingRun(); !reflect.DeepEqual(keys, []string{"formbricks-SY-1", "formbricks-SY-2"}) || !reflect.DeepEqual(going, []string{"formbricks-SY-2"}) {
		t.Fatalf("sandboxes %v going %v", keys, going)
	}
	// The kept sandbox's ticket has no place of its own: its next run waits for one.
	err := runs.Handle(ctx, start(t, "run-3", specOf("SY-1", "run-3")))
	var declined *commands.Declined
	if !errors.As(err, &declined) || declined.Code != commands.DeclinedFull {
		t.Fatalf("the kept sandbox's ticket on a full host: %v", err)
	}

	// Full or not, the kept sandbox is removed, and the host says so at once.
	told = 0
	if err := runs.Handle(ctx, command(t, map[string]any{"id": 3, "type": "run.remove", "run_id": "run-1"})); err != nil {
		t.Fatalf("a remove on a full host: %v", err)
	}
	if keys := runs.SandboxKeys(); !reflect.DeepEqual(keys, []string{"formbricks-SY-2"}) || told != 1 || driver.count("remove formbricks-SY-1") != 1 {
		t.Fatalf("sandboxes %v told %d calls %v", keys, told, driver.calls)
	}
	if going := runs.SandboxesWithGoingRun(); !reflect.DeepEqual(going, []string{"formbricks-SY-2"}) {
		t.Fatalf("going after the remove: %v", going)
	}
}

// A runner that ended by itself gives its place back at the report that reads it gone; an agent that restarted reads
// its runners before it declines a start, so a kept sandbox from before costs nothing and a going run still counts.
func TestTheRunsGoingAreReadAtEachReportAndOnceByAnAgentThatRestarted(t *testing.T) {
	dir := t.TempDir()
	runs, driver, _, _ := newRuns(t, dir)
	ctx := context.Background()
	second := strings.ReplaceAll(strings.ReplaceAll(runSpec, "SY-1", "SY-2"), "run-1", "run-2")
	third := strings.ReplaceAll(strings.ReplaceAll(runSpec, "SY-1", "SY-3"), "run-1", "run-3")
	for _, c := range []commands.Command{start(t, "run-1", runSpec), start(t, "run-2", second)} {
		if err := runs.Handle(ctx, c); err != nil {
			t.Fatal(err)
		}
	}
	if going := runs.SandboxesWithGoingRun(); !reflect.DeepEqual(going, []string{"formbricks-SY-1", "formbricks-SY-2"}) {
		t.Fatalf("going %v", going)
	}
	// Both runners ended by themselves, past the start's grace: the report that reads them gives both places back.
	past := time.Now().Add(RunnerStartGrace + time.Second)
	driver.state = sandbox.StateIdle
	if _, places, _ := runs.ReportedWithPlaces(ctx, past); places != 0 || len(runs.SandboxesWithGoingRun()) != 0 {
		t.Fatalf("places %d going %v", places, runs.SandboxesWithGoingRun())
	}

	// The agent restarted with both sandboxes kept, and one runner up again.
	old := time.Now().Add(-RunnerStartGrace - time.Second)
	for _, runID := range []string{"run-1", "run-2"} {
		if err := os.Chtimes(filepath.Join(dir, "started", runID), old, old); err != nil {
			t.Fatal(err)
		}
	}
	runs, driver, _, _ = newRuns(t, dir)
	runs.SetLimits(&capacity.Limits{Places: 1, Tickets: 1})
	err := runs.Handle(ctx, start(t, "run-3", third))
	var declined *commands.Declined
	if !errors.As(err, &declined) || declined.Code != commands.DeclinedFull || declined.Reason != "the host has no place left: a run is going for 2 other tickets, of the 1 it takes" {
		t.Fatalf("runners up after a restart: %v", err)
	}
	healthReads := driver.count("health ")
	if err := runs.Handle(ctx, start(t, "run-3", third)); !errors.As(err, &declined) || driver.count("health ") != healthReads {
		t.Fatalf("a second start asks no runner: %v, health reads %d then %d", err, healthReads, driver.count("health "))
	}
	// Restarted again, with no runner up: the two kept sandboxes hold nothing.
	stoppedRuns, stoppedDriver, _, _ := newRuns(t, dir)
	stoppedDriver.state = sandbox.StateIdle
	stoppedRuns.SetLimits(&capacity.Limits{Places: 1, Tickets: 1})
	if got := stoppedRuns.full(ctx, "formbricks-SY-3"); got != nil {
		t.Fatalf("kept sandboxes with no runner after a restart: %v", got)
	}
}

// queueingDriver is a driver whose sandboxes' heavy steps wait for their turn (sandbox.HeavySteps).
type queueingDriver struct {
	*sandboxes
	queue heavy.Queue
}

func (d *queueingDriver) HeavySteps() *heavy.Queue { return &d.queue }

func TestTheHostsLimitsHoldItsHeavySteps(t *testing.T) {
	runs, driver, _, _ := newRuns(t, t.TempDir())
	queueing := &queueingDriver{sandboxes: driver}
	runs.Sandboxes = queueing
	runs.SetLimits(&capacity.Limits{Places: 2, Tickets: 2, HeavySteps: 1})
	if _, err := queueing.queue.Wait(context.Background(), heavy.Step{Holder: "a"}, nil); err != nil {
		t.Fatal(err)
	}
	waited := make(chan error, 1)
	go func() {
		_, err := queueing.queue.Wait(context.Background(), heavy.Step{Holder: "b"}, func([]string) { runs.SetLimits(nil) })
		waited <- err
	}()
	if err := <-waited; err != nil {
		t.Fatal(err)
	}
}

func TestAGitHubJobTakesItsPlacesShareOfTheDisk(t *testing.T) {
	runs, _, _, _ := newRuns(t, t.TempDir())
	whole := capacity.Limits{Places: 1}.PlaceDiskGB(machine.DiskGB())
	// A start may come before Symphony's limits: the job is capped all the same.
	if gb := runs.PlaceDiskGB(); gb != whole || float64(gb) >= machine.DiskGB() {
		t.Fatalf("%d GB of %v with no limits", gb, machine.DiskGB())
	}
	runs.SetLimits(&capacity.Limits{Places: 2})
	if gb := runs.PlaceDiskGB(); gb > whole/2 {
		t.Fatalf("%d GB of %d", gb, whole)
	}
}

// A report's reading of the runners that began before a run.stop does not give the stopped run its place back, and one
// that found a run gone takes its place whatever came since, but never that of a later run in the same sandbox.
func TestAReadingTakenBeforeACommandDoesNotUndoIt(t *testing.T) {
	runs, driver, _, _ := newRuns(t, t.TempDir())
	ctx := context.Background()
	if err := runs.Handle(ctx, start(t, "run-1", runSpec)); err != nil {
		t.Fatal(err)
	}
	runs.startingMu.Lock()
	before := runs.goingChanges
	runs.startingMu.Unlock()
	if err := runs.Handle(ctx, command(t, map[string]any{"id": 2, "type": "run.stop", "run_id": "run-1"})); err != nil {
		t.Fatal(err)
	}
	// The reading saw run-1 going, before the stop.
	runs.keepRead(map[string]string{"formbricks-SY-1": "run-1"}, map[string]string{}, map[string]string{}, before)
	if going := runs.SandboxesWithGoingRun(); len(going) != 0 {
		t.Fatalf("the stopped run got its place back: %v", going)
	}

	// The ticket's next run started since a reading that found run-1 gone: the place is run-2's.
	driver.state = sandbox.StateIdle
	if err := runs.Handle(ctx, start(t, "run-2", strings.ReplaceAll(runSpec, "run-1", "run-2"))); err != nil {
		t.Fatal(err)
	}
	runs.keepRead(map[string]string{}, map[string]string{"formbricks-SY-1": "run-1"}, map[string]string{}, before)
	if going := runs.SandboxesWithGoingRun(); !reflect.DeepEqual(going, []string{"formbricks-SY-1"}) {
		t.Fatalf("a reading of the run before it took the next run's place: %v", going)
	}
	runs.startingMu.Lock()
	now := runs.goingChanges
	runs.startingMu.Unlock()
	runs.keepRead(map[string]string{}, map[string]string{"formbricks-SY-1": "run-2"}, map[string]string{}, now-1)
	if going := runs.SandboxesWithGoingRun(); len(going) != 0 {
		t.Fatalf("a run read gone kept its place: %v", going)
	}
}
