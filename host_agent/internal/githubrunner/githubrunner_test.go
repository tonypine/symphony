package githubrunner

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"reflect"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// fakeMachine holds runners in memory. wait, when set, holds a start until it is closed; afterRead, when set, runs once a
// listing was read and before it is answered.
type fakeMachine struct {
	mu                          sync.Mutex
	afterRead                   func()
	runners                     map[string]Found
	started                     []Start
	prepared                    int
	ready, prepare, fails, list error
	removes                     error
	// removing, when set, holds a removal until it is closed.
	removing chan struct{}
	wait     chan struct{}
	// whileReady, when set, runs inside Ready: what a job VM that goes during the check does.
	whileReady func()
	// readies counts the calls of Ready.
	readies int
}

func (m *fakeMachine) Ready(context.Context) error {
	m.mu.Lock()
	m.readies++
	whileReady := m.whileReady
	m.mu.Unlock()
	if whileReady != nil {
		whileReady()
	}
	return m.ready
}

// asked is how many times Ready was called.
func (m *fakeMachine) asked() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.readies
}

func (m *fakeMachine) Prepare(context.Context) error {
	m.prepared++
	return m.prepare
}

func (m *fakeMachine) Start(_ context.Context, start Start) error {
	if m.wait != nil {
		<-m.wait
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	m.started = append(m.started, start)
	if m.fails != nil {
		return m.fails
	}
	m.runners[start.ID] = Found{ID: start.ID, Running: true}
	return nil
}

func (m *fakeMachine) List(context.Context) ([]Found, error) {
	m.mu.Lock()
	found := []Found{}
	for _, runner := range m.runners {
		found = append(found, runner)
	}
	afterRead := m.afterRead
	m.afterRead = nil
	m.mu.Unlock()
	if afterRead != nil {
		afterRead()
	}
	return found, m.list
}

func (m *fakeMachine) AwaitEnd(ctx context.Context, id string) error {
	for ctx.Err() == nil {
		m.mu.Lock()
		running := m.runners[id].Running
		m.mu.Unlock()
		if !running {
			return nil
		}
		time.Sleep(time.Millisecond)
	}
	return ctx.Err()
}

func (m *fakeMachine) put(runner Found) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.runners[runner.ID] = runner
}

func (m *fakeMachine) Remove(_ context.Context, id string) error {
	if m.removing != nil {
		<-m.removing
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.removes != nil {
		return m.removes
	}
	delete(m.runners, id)
	return nil
}

func newRunners() (*Runners, *fakeMachine) {
	machine := &fakeMachine{runners: map[string]Found{}}
	return &Runners{
		Machine:   machine,
		Configure: func(_ context.Context, id string) (string, error) { return "jit-" + id, nil },
		MemoryMB:  func() int { return 4096 },
		DiskGB:    func() int { return 30 },
		Log:       log.New(io.Discard, "", 0),
	}, machine
}

func command(kind, id, repository string) commands.Command {
	data, _ := json.Marshal(map[string]string{"runner_id": id, "repository": repository})
	return commands.Command{Type: kind, Data: data}
}

// awaited is the report once no runner is starting.
func awaited(t *testing.T, runners *Runners) []manifest.GitHubRunner {
	t.Helper()
	for range 500 {
		reported := runners.Reported(context.Background())
		if !slices.ContainsFunc(reported, func(runner manifest.GitHubRunner) bool { return runner.State == manifest.GitHubRunnerStarting }) {
			return reported
		}
		time.Sleep(2 * time.Millisecond)
	}
	t.Fatal("still starting")
	return nil
}

// A job VM that goes during the readiness check waits for the reading of its use to end, and that reading asks which
// runners are at work: the answer must not wait for the check.
func TestTheRunnersAtWorkAreAnsweredWhileAReadinessCheckGoesOn(t *testing.T) {
	runners, machine := newRunners()
	machine.wait = make(chan struct{})
	defer close(machine.wait)
	ctx := context.Background()
	if err := runners.Handle(ctx, command(StartType, "rnr_1", "web")); err != nil {
		t.Fatal(err)
	}
	// The start asks whether the machine is ready too: the check below is the one after it.
	for range 500 {
		if machine.asked() > 0 {
			break
		}
		time.Sleep(2 * time.Millisecond)
	}
	var atWork []string
	whileReady := func() {
		answered := make(chan []string)
		go func() { answered <- runners.AtWork() }()
		select {
		case atWork = <-answered:
		case <-time.After(5 * time.Second):
			t.Error("the runners at work waited for the readiness check")
		}
	}
	machine.mu.Lock()
	machine.whileReady = whileReady
	machine.mu.Unlock()
	runners.Readiness(ctx)
	if !slices.Equal(atWork, []string{"rnr_1"}) {
		t.Fatalf("at work %v", atWork)
	}
}

// A reading of a VM's use asks who is at work at any time: a runner is, from its start to its end, though no report was made
// in between, and though its end cannot be waited for. That one ended is then known from the next report.
func TestARunnerIsAtWorkFromItsStartToItsEndWithNoReportInBetween(t *testing.T) {
	for _, awaitable := range []bool{true, false} {
		runners, machine := newRunners()
		changed, unawaited := make(chan struct{}, 10), make(chan struct{}, 10)
		runners.Changed = func() { changed <- struct{}{} }
		if !awaitable {
			runners.Machine = unawaitedMachine{machine}
			runners.Log = log.New(writerFunc(func(text []byte) (int, error) { unawaited <- struct{}{}; return len(text), nil }), "", 0)
		}
		ctx := context.Background()
		if err := runners.Handle(ctx, command(StartType, "rnr_1", "web")); err != nil {
			t.Fatal(err)
		}
		// A start asks for a report as it begins and once it ended.
		<-changed
		<-changed
		if !awaitable {
			<-unawaited
		}
		if atWork := runners.AtWork(); !slices.Equal(atWork, []string{"rnr_1"}) {
			t.Fatalf("awaitable %t: at work once started %v", awaitable, atWork)
		}
		machine.put(Found{ID: "rnr_1"})
		if awaitable {
			<-changed
		} else {
			runners.Reported(ctx)
		}
		if atWork := runners.AtWork(); len(atWork) != 0 {
			t.Fatalf("awaitable %t: at work once ended %v", awaitable, atWork)
		}
	}
}

func TestARunnerStartsOnceRunsAndIsRemovedOnceItsEndWasTaken(t *testing.T) {
	runners, machine := newRunners()
	machine.wait = make(chan struct{})
	ctx := context.Background()
	for range 2 {
		if err := runners.Handle(ctx, command(StartType, "rnr_1", "web")); err != nil {
			t.Fatal(err)
		}
	}
	if reported := runners.Reported(ctx); len(reported) != 1 || reported[0].State != manifest.GitHubRunnerStarting {
		t.Fatalf("reported %+v", reported)
	}
	if err := runners.HoldForUpdate(ctx); err == nil {
		t.Fatal("updated over a start")
	}
	if atWork := runners.AtWork(); !slices.Equal(atWork, []string{"rnr_1"}) {
		t.Fatalf("at work %v", atWork)
	}
	close(machine.wait)
	if reported := awaited(t, runners); len(reported) != 1 || reported[0].State != manifest.GitHubRunnerRunning {
		t.Fatalf("reported %+v", reported)
	}
	if atWork := runners.AtWork(); !slices.Equal(atWork, []string{"rnr_1"}) {
		t.Fatalf("at work %v", atWork)
	}
	if err := runners.Handle(ctx, command(StartType, "rnr_1", "web")); err != nil || len(machine.started) != 1 {
		t.Fatalf("err = %v, started %+v", err, machine.started)
	}
	if want := (Start{ID: "rnr_1", Repository: "web", Configuration: "jit-rnr_1", MemoryMB: 4096, DiskGB: 30}); machine.started[0] != want || machine.prepared != 1 {
		t.Fatalf("started %+v", machine.started)
	}
	if err := runners.HoldForUpdate(ctx); err == nil {
		t.Fatal("updated over a job")
	}

	disks := []manifest.GitHubRunnerDisk{{Name: "docker", SizeBytes: 12 << 30, Reused: true, Full: true, Start: &manifest.DiskUse{UsedBytes: 3 << 30, UsedInodes: 7},
		Peak: &manifest.DiskUse{UsedBytes: 12 << 30, UsedInodes: 9}}, {Name: "cache", SizeBytes: 4 << 30, MadeWhy: "none was kept"}}
	machine.put(Found{ID: "rnr_1", Status: 137, Why: "It was killed.", Output: "last", Disks: disks})
	reported := runners.Reported(ctx)
	if want := (manifest.GitHubRunner{ID: "rnr_1", State: manifest.GitHubRunnerEnded, Broke: true, Why: "It was killed.", Output: "last", Disks: disks}); len(reported) != 1 || !reflect.DeepEqual(reported[0], want) {
		t.Fatalf("reported %+v", reported)
	}
	machine.removes = errors.New("busy")
	runners.Taken(ctx, reported)
	if len(runners.Reported(ctx)) != 1 {
		t.Fatal("not removed, and no longer said")
	}
	machine.removes = nil
	logs := &strings.Builder{}
	runners.Log.SetOutput(logs)
	runners.Taken(ctx, reported)
	const said = "GitHub runner rnr_1 ended: docker disk of 12.0 GB, kept from the last job, 3.0 GB and 7 files at the start, 12.0 GB and 9 files at most, FULL; " +
		"cache disk of 4.0 GB, made new (none was kept)"
	if !strings.Contains(logs.String(), said) {
		t.Fatalf("logs %s", logs)
	}
	if reported := runners.Reported(ctx); reported == nil || len(reported) != 0 {
		t.Fatalf("reported %+v", reported)
	}
	if err := runners.HoldForUpdate(ctx); err != nil {
		t.Fatal(err)
	}
	if err := runners.Handle(ctx, command(StartType, "rnr_2", "web")); err == nil {
		t.Fatal("started while the agent is updated")
	}
	runners.ReleaseUpdateHold()
	if err := runners.Handle(ctx, command(StartType, "rnr_2", "web")); err != nil {
		t.Fatal(err)
	}
	awaited(t, runners)
}

// Symphony asks for the update as it takes the last runner's end, which is when the agent removes that runner.
func TestAnUpdateWaitsForTheRemovalOfAnEndedRunner(t *testing.T) {
	runners, machine := newRunners()
	machine.removing = make(chan struct{})
	machine.put(Found{ID: "rnr_1"})
	taken := make(chan struct{})
	go func() {
		defer close(taken)
		runners.Taken(context.Background(), []manifest.GitHubRunner{{ID: "rnr_1", State: manifest.GitHubRunnerEnded}})
	}()
	for going := 0; going == 0; time.Sleep(time.Millisecond) {
		runners.mu.Lock()
		going = len(runners.removals)
		runners.mu.Unlock()
	}

	// An agent told to end meanwhile stops waiting.
	ended, end := context.WithCancel(context.Background())
	end()
	if err := runners.HoldForUpdate(ended); !errors.Is(err, context.Canceled) {
		t.Fatalf("err = %v", err)
	}
	held := make(chan error, 1)
	go func() { held <- runners.HoldForUpdate(context.Background()) }()
	close(machine.removing)
	if err := <-held; err != nil {
		t.Fatal(err)
	}
	<-taken
	if found, _ := machine.List(context.Background()); len(found) != 0 {
		t.Fatalf("held while %+v is still there", found)
	}
}

// Symphony sends a runner's start again while it waits for it. One whose listing was read before the first start ended, and
// that takes its lock after, finds the runner started all the same: nothing starts, is asked for or is removed again, and
// the runner runs on.
func TestAStartSentAgainAsTheFirstEndsDoesNothing(t *testing.T) {
	runners, machine := newRunners()
	machine.wait = make(chan struct{})
	configured := 0
	runners.Configure = func(_ context.Context, id string) (string, error) { configured++; return "jit-" + id, nil }
	ctx := context.Background()
	if err := runners.Handle(ctx, command(StartType, "rnr_1", "web")); err != nil {
		t.Fatal(err)
	}
	// The second start's listing is read while the first start waits; the first then ends before the second takes the lock.
	machine.afterRead = func() {
		close(machine.wait)
		awaited(t, runners)
	}
	if err := runners.Handle(ctx, command(StartType, "rnr_1", "web")); err != nil {
		t.Fatal(err)
	}
	awaited(t, runners)
	if len(machine.started) != 1 || configured != 1 || !machine.runners["rnr_1"].Running {
		t.Fatalf("started %+v, configured %d times, runners %+v", machine.started, configured, machine.runners)
	}
}

// A runner's end frees its place: Symphony is told at once, by an agent that started after the runner too, and whether it had a job.
func TestTheEndOfARunnerIsReportedAtOnceWithWhetherItTookAJob(t *testing.T) {
	runners, machine := newRunners()
	changed := make(chan struct{}, 10)
	runners.Changed = func() { changed <- struct{}{} }
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	machine.put(Found{ID: "rnr_1", Running: true})
	for range 2 {
		if reported := runners.Reported(ctx); len(reported) != 1 || reported[0].TookJob {
			t.Fatalf("reported %+v", reported)
		}
	}
	machine.put(Found{ID: "rnr_1", Running: true, TookJob: true})
	if reported := runners.Reported(ctx); !reported[0].TookJob || reported[0].State != manifest.GitHubRunnerRunning {
		t.Fatalf("reported %+v", reported)
	}
	machine.put(Found{ID: "rnr_1", TookJob: true})
	select {
	case <-changed:
	case <-time.After(5 * time.Second):
		t.Fatal("its end waits for the next report")
	}
	if want, reported := (manifest.GitHubRunner{ID: "rnr_1", State: manifest.GitHubRunnerEnded, TookJob: true}), runners.Reported(ctx); len(reported) != 1 || !reflect.DeepEqual(reported[0], want) {
		t.Fatalf("reported %+v", reported)
	}
	if len(changed) != 0 {
		t.Fatal("its end was reported more than once")
	}
}

// unawaitedMachine can't wait for a runner's end.
type unawaitedMachine struct{ *fakeMachine }

func (unawaitedMachine) AwaitEnd(context.Context, string) error { return errors.New("no daemon") }

func TestAnEndThatCantBeWaitedForIsSaidAndAsksForNoReport(t *testing.T) {
	runners, machine := newRunners()
	said := make(chan string, 1)
	runners.Machine, runners.Log = unawaitedMachine{machine}, log.New(writerFunc(func(text []byte) (int, error) {
		said <- string(text)
		return len(text), nil
	}), "", 0)
	runners.Changed = func() { t.Error("a report was asked for: one that fails each time would be asked for without end") }
	machine.put(Found{ID: "rnr_1", Running: true})
	runners.Reported(context.Background())
	if text := <-said; !strings.Contains(text, "the end of GitHub runner rnr_1 could not be waited for: no daemon") {
		t.Fatal(text)
	}
}

func TestARunnersOwnOutputSaysWhetherItTookAJob(t *testing.T) {
	for output, want := range map[string]bool{
		"\n√ Connected to GitHub\n\nCurrent runner version: '2.339.1'\n2026-12-18 20:37:45Z: Listening for Jobs\n":                                                                                       false,
		"2026-12-18 20:37:45Z: Listening for Jobs\n2026-12-18 20:37:50Z: Running job: disk-cap\n":                                                                                                        true,
		"2026-12-18 20:37:50Z: Running job: disk-cap\r\n2026-12-18 20:39:02Z: Job disk-cap completed with result: Failed\nRunner listener exit with 0 return code, stop the service, no retry needed.\n": true,
		"An error occurred: Not configured. Not Running job: x\n":                                                                                                                                        false,
		"": false,
	} {
		if SaysItTookAJob(output) != want {
			t.Errorf("%q: not %t", output, want)
		}
	}
}

// removingMachine's removals take until release says so.
type removingMachine struct {
	*fakeMachine
	begun   chan string
	release chan error
}

func (m *removingMachine) Remove(_ context.Context, id string) error {
	m.begun <- id
	return <-m.release
}

// The heartbeat and a pass report at once as the agent starts, and Symphony may stop the runner meanwhile: one removal goes on
// for all of them, as a second would kill what the first runs as the account. One that failed is done again by the next report.
func TestARunnerIsRemovedByOneAtATime(t *testing.T) {
	runners, fake := newRunners()
	machine := &removingMachine{fakeMachine: fake, begun: make(chan string, 9), release: make(chan error)}
	runners.Machine = machine
	ctx := context.Background()
	said := []manifest.GitHubRunner{{ID: "rnr_1", State: manifest.GitHubRunnerEnded}}
	for _, failure := range []error{errors.New("busy"), nil} {
		stopped, done := make(chan error, 1), make(chan struct{}, 2)
		go func() { runners.Taken(ctx, said); done <- struct{}{} }()
		<-machine.begun
		go func() { runners.Taken(ctx, said); done <- struct{}{} }()
		go func() { stopped <- runners.Handle(ctx, command(StopType, "rnr_1", "web")) }()
		select {
		case <-machine.begun:
			t.Fatal("a second removal began beside the first")
		case <-time.After(100 * time.Millisecond):
		}
		machine.release <- failure
		if err := <-stopped; !errors.Is(err, failure) {
			t.Fatalf("stop: %v", err)
		}
		<-done
		<-done
	}
}

func TestAStartThatFailsSaysWhyUntilItWasTaken(t *testing.T) {
	for name, breaks := range map[string]func(*Runners, *fakeMachine){
		"not ready": func(_ *Runners, m *fakeMachine) { m.ready = errors.New("broken") },
		"no image":  func(_ *Runners, m *fakeMachine) { m.prepare = errors.New("broken") },
		"no configuration": func(r *Runners, _ *fakeMachine) {
			r.Configure = func(context.Context, string) (string, error) { return "", errors.New("broken") }
		},
		"no container": func(_ *Runners, m *fakeMachine) { m.fails = errors.New("broken") },
	} {
		runners, machine := newRunners()
		changed := make(chan struct{}, 8)
		runners.Changed = func() { changed <- struct{}{} }
		breaks(runners, machine)
		if err := runners.Handle(context.Background(), command(StartType, "rnr_1", "web")); err != nil {
			t.Fatal(err)
		}
		reported := awaited(t, runners)
		if len(reported) != 1 || reported[0].State != manifest.GitHubRunnerEnded || reported[0].Broke || !strings.Contains(reported[0].Why, "broken") {
			t.Fatalf("%s: reported %+v", name, reported)
		}
		runners.Taken(context.Background(), reported)
		if left := runners.Reported(context.Background()); len(left) != 0 {
			t.Fatalf("%s: left %+v", name, left)
		}
		<-changed
	}
}

func TestARunnerSymphonyStoppedDidNotBreak(t *testing.T) {
	runners, machine := newRunners()
	machine.runners["rnr_1"] = Found{ID: "rnr_1", Running: true}
	machine.removes = errors.New("busy")
	if err := runners.Handle(context.Background(), command(StopType, "rnr_1", "")); err == nil {
		t.Fatal("not removed, and no error")
	}
	machine.runners["rnr_1"] = Found{ID: "rnr_1", Status: 143}
	if reported := runners.Reported(context.Background()); len(reported) != 1 || reported[0].Broke {
		t.Fatalf("reported %+v", reported)
	}
}

func TestGitHubsProgramThatDiedBrokeThoughItsScriptEndedWell(t *testing.T) {
	runners, machine := newRunners()
	machine.runners["rnr_1"] = Found{ID: "rnr_1", Output: "Exiting with unknown error code: 137\nExiting runner...\n"}
	if reported := runners.Reported(context.Background()); !reported[0].Broke || reported[0].Why == "" {
		t.Fatalf("reported %+v", reported)
	}
	machine.runners["rnr_1"] = Found{ID: "rnr_1", Output: "Runner listener exit with 0 return code, stop the service, no retry needed.\n"}
	if reported := runners.Reported(context.Background()); reported[0].Broke {
		t.Fatalf("reported %+v", reported)
	}
}

func TestWhatCantBeReadIsNotSaidToBeNone(t *testing.T) {
	runners, machine := newRunners()
	machine.list = errors.New("no docker")
	if reported := runners.Reported(context.Background()); reported != nil {
		t.Fatalf("reported %+v", reported)
	}
	if runners.Handle(context.Background(), command(StartType, "rnr_1", "web")) == nil || runners.HoldForUpdate(context.Background()) == nil {
		t.Fatal("went on without knowing what runs")
	}
}

func TestACommandThatNamesNoRunnerOrRepositoryIsDeclined(t *testing.T) {
	runners, _ := newRunners()
	for _, asked := range []commands.Command{command(StartType, "../x", "web"), command(StartType, "rnr_1", "a/b"), {Type: StopType, Data: json.RawMessage("[]")}} {
		var declined *commands.Declined
		if err := runners.Handle(context.Background(), asked); !errors.As(err, &declined) {
			t.Fatalf("err = %v", err)
		}
	}
}

func TestReadinessIsReadOnceAMinute(t *testing.T) {
	runners, machine := newRunners()
	if said := runners.Readiness(context.Background()); !said.Ready {
		t.Fatalf("%+v", said)
	}
	machine.ready = errors.New("no Docker")
	if said := runners.Readiness(context.Background()); !said.Ready {
		t.Fatal("read again at once")
	}
	runners.readyAt = time.Now().Add(-2 * readyFor)
	if said := runners.Readiness(context.Background()); said.Ready || said.Problem != "no Docker" {
		t.Fatalf("%+v", said)
	}
}

type fullMachineError struct{}

func (fullMachineError) Error() string { return "two macOS VMs run" }
func (fullMachineError) NoPlace() bool { return true }

func TestReadinessSaysWhenAllItLacksIsAPlace(t *testing.T) {
	runners, machine := newRunners()
	machine.ready = fmt.Errorf("the job VM: %w", fullMachineError{})
	if said := runners.Readiness(context.Background()); said.Ready || !said.Full || said.Problem == "" {
		t.Fatalf("%+v", said)
	}
	machine.ready = errors.New("no tart")
	runners.readyAt = time.Now().Add(-2 * readyFor)
	if said := runners.Readiness(context.Background()); said.Full {
		t.Fatalf("a missing tool is not a full Mac: %+v", said)
	}
}

func TestAStopDuringAStartEndsTheRunnerOnceItStarted(t *testing.T) {
	runners, machine := newRunners()
	machine.wait = make(chan struct{})
	ctx := context.Background()
	if err := runners.Handle(ctx, command(StartType, "rnr_1", "web")); err != nil {
		t.Fatal(err)
	}
	if err := runners.Handle(ctx, command(StopType, "rnr_1", "")); err != nil {
		t.Fatal(err)
	}
	close(machine.wait)
	reported := awaited(t, runners)
	if slices.ContainsFunc(reported, func(runner manifest.GitHubRunner) bool {
		return runner.State == manifest.GitHubRunnerRunning || runner.Broke
	}) {
		t.Fatalf("reported %+v", reported)
	}
	if found, _ := machine.List(ctx); len(found) != 0 {
		t.Fatalf("still on the machine: %+v", found)
	}

	machine.wait = make(chan struct{})
	if err := runners.Handle(ctx, command(StartType, "rnr_2", "web")); err != nil {
		t.Fatal(err)
	}
	if err := runners.Handle(ctx, command(StopType, "rnr_2", "")); err != nil {
		t.Fatal(err)
	}
	machine.removes = errors.New("busy")
	close(machine.wait)
	reported = awaited(t, runners)
	if len(reported) != 1 || reported[0].State != manifest.GitHubRunnerEnded || reported[0].Broke || !strings.Contains(reported[0].Why, "busy") {
		t.Fatalf("reported %+v", reported)
	}
	machine.removes = nil
	runners.Taken(ctx, reported)
	if found, _ := machine.List(ctx); len(found) != 0 {
		t.Fatalf("still on the machine: %+v", found)
	}
}

// TestAStopAsAStartReturnsEndsTheRunner has the stop come between the start's look at whether it was stopped and its
// end. It holds the runners' lock while the start, then the stop, wait for it, and takes it back once at once: the
// start, woken late, puts the lock in Go's starvation mode, which hands it to each waiter in turn.
func TestAStopAsAStartReturnsEndsTheRunner(t *testing.T) {
	for attempt := range 5 {
		runners, machine := newRunners()
		machine.wait = make(chan struct{})
		if err := runners.Handle(context.Background(), command(StartType, "rnr_1", "web")); err != nil {
			t.Fatal(err)
		}
		runners.mu.Lock()
		close(machine.wait)
		time.Sleep(5 * time.Millisecond)
		stopped := make(chan error, 1)
		go func() { stopped <- runners.Handle(context.Background(), command(StopType, "rnr_1", "")) }()
		time.Sleep(5 * time.Millisecond)
		runners.mu.Unlock()
		runners.mu.Lock()
		time.Sleep(5 * time.Millisecond)
		runners.mu.Unlock()
		if err := <-stopped; err != nil {
			t.Fatal(err)
		}
		awaited(t, runners)
		if found, _ := machine.List(context.Background()); len(found) != 0 {
			t.Fatalf("attempt %d: still on the machine after its stop: %+v", attempt, found)
		}
	}
}
