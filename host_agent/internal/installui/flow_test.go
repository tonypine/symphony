package installui

import (
	"context"
	"errors"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/status"
)

// servedBuild is the agent build Symphony serves in these tests.
const servedBuild = "5f1c0d6b0e1e9e3a7d1f2c4b6a8e0d2c4f6a8b0c2e4d6f8a0b2c4e6d8f0a2b4c"

// fakeAgent is the installed agent: none until installed, waiting for a code until paired. Its
// build is the served one unless build says another ("" for an agent too old to name it); an
// install puts the served one in place.
type fakeAgent struct {
	mu        sync.Mutex
	installed bool
	paired    bool
	codes     []string
	refuse    error
	build     *string
}

func (a *fakeAgent) Snapshot(context.Context) (*status.Snapshot, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if !a.installed {
		return nil, errors.New("connection refused")
	}
	snapshot := &status.Snapshot{WaitingForPairing: !a.paired, AgentDigest: servedBuild}
	if a.build != nil {
		snapshot.AgentDigest = *a.build
	}
	if a.paired {
		snapshot.Settings = &channel.VMSettings{Current: &chosen}
		snapshot.VM = status.VM{Exists: true, State: "Running", GuestReachable: true}
		snapshot.HostVM = &status.HostVM{LastReportedAt: "2026-12-08T10:00:00Z"}
		snapshot.HostVMReported = true
	}
	return snapshot, nil
}

func (a *fakeAgent) Pair(_ context.Context, code string) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.codes = append(a.codes, code)
	if a.refuse != nil {
		err := a.refuse
		a.refuse = nil
		return err
	}
	a.paired = true
	return nil
}

// flowFor is a flow over agent whose install installs it, or fails with installErr once.
func flowFor(agent *fakeAgent, installErr error) (*Flow, *int) {
	installs := 0
	var mu sync.Mutex
	flow := &Flow{
		Agent:        agent,
		Every:        time.Millisecond,
		ServedDigest: func(context.Context) (string, error) { return servedBuild, nil },
		Install: func(_ context.Context, report func(Event)) error {
			mu.Lock()
			installs++
			fail := installErr
			installErr = nil
			mu.Unlock()
			report(Event{Kind: EventDoing, Text: "Turning on Hyper-V"})
			report(Event{Kind: EventRestart})
			if fail != nil {
				return fail
			}
			agent.mu.Lock()
			agent.installed, agent.build = true, nil
			agent.mu.Unlock()
			return nil
		},
	}
	return flow, &installs
}

func waitFor(t *testing.T, flow *Flow, what string, done func(View) bool) View {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for {
		view := flow.View()
		if done(view) {
			return view
		}
		if time.Now().After(deadline) {
			t.Fatalf("never: %s; view %+v", what, view)
		}
		time.Sleep(time.Millisecond)
	}
}

func TestACodeTypedAtInstallIsSentOnceTheAgentWaitsForIt(t *testing.T) {
	agent := &fakeAgent{}
	flow, installs := flowFor(agent, nil)
	trayStarted := make(chan struct{}, 1)
	flow.AfterInstall = func() { trayStarted <- struct{}{} }
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go flow.Run(ctx)

	view := waitFor(t, flow, "the install is offered", func(v View) bool { return v.Action == ActionInstall })
	if !view.CodeShown || !view.CodeOpen || !view.CanClose {
		t.Fatalf("view %+v", view)
	}
	flow.Submit(ctx, "b9qt ak8c x")
	if view := flow.View(); view.CodeProblem != ErrBadCode.Error() || *installs != 0 {
		t.Fatalf("a bad code installs nothing: %+v", view)
	}
	flow.Submit(ctx, "b9qt ak8c")
	view = waitFor(t, flow, "joined", func(v View) bool { return v.Joined })
	if view.Action != ActionNone || view.CodeOpen || view.CodeProblem != "" || !view.RestartNeeded || !view.CanClose {
		t.Fatalf("view %+v", view)
	}
	<-trayStarted
	agent.mu.Lock()
	defer agent.mu.Unlock()
	if *installs != 1 || len(agent.codes) != 1 || agent.codes[0] != "B9QT-AK8C" {
		t.Fatalf("installs %d, codes %v", *installs, agent.codes)
	}
}

func TestAFailedInstallIsRetriedAndAWindowCannotCloseWhileItRuns(t *testing.T) {
	agent := &fakeAgent{}
	flow, installs := flowFor(agent, errors.New("Windows did not give the installer administrator rights. Try again and answer Yes."))
	release := make(chan struct{})
	install := flow.Install
	flow.Install = func(ctx context.Context, report func(Event)) error {
		<-release
		return install(ctx, report)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go flow.Run(ctx)
	waitFor(t, flow, "the install is offered", func(v View) bool { return v.Action == ActionInstall })
	flow.Submit(ctx, "B9QT-AK8C")
	view := flow.View()
	if view.CanClose || view.Action != ActionNone || view.Steps[0].State != Running {
		t.Fatalf("while installing: %+v", view)
	}
	flow.Submit(ctx, "B9QT-AK8C") // no second install while one runs
	release <- struct{}{}
	view = waitFor(t, flow, "the retry", func(v View) bool { return v.Action == ActionRetry })
	if view.Steps[0].State != Failed || view.Steps[0].Detail != "Windows did not give the installer administrator rights. Try again and answer Yes." {
		t.Fatalf("failed: %+v", view.Steps[0])
	}
	flow.Submit(ctx, "B9QT-AK8C")
	release <- struct{}{}
	waitFor(t, flow, "joined", func(v View) bool { return v.Joined })
	if *installs != 2 {
		t.Fatalf("installs %d", *installs)
	}
}

func TestARefusedCodeIsSaidInPlainWordsAndAnotherOneJoins(t *testing.T) {
	agent := &fakeAgent{installed: true, refuse: &PairingError{Code: "expired"}}
	flow, installs := flowFor(agent, nil)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go flow.Run(ctx)

	// Opened again on an installed agent (the Start menu): no install, the code is asked for.
	view := waitFor(t, flow, "the code is asked for", func(v View) bool { return v.Action == ActionJoin })
	if !view.CodeOpen || view.Steps[0].State != Done || view.Steps[1].State != Waiting {
		t.Fatalf("view %+v", view)
	}
	flow.Submit(ctx, "B9QT-AK8C")
	view = waitFor(t, flow, "the refusal", func(v View) bool { return v.Action == ActionRetry })
	if view.Steps[1].State != Failed || view.Steps[1].Detail != "This code has expired. Get a new one in Symphony." || !view.CodeOpen {
		t.Fatalf("view %+v", view.Steps[1])
	}
	flow.Submit(ctx, "K7MP-2XQD")
	waitFor(t, flow, "joined", func(v View) bool { return v.Joined })
	agent.mu.Lock()
	defer agent.mu.Unlock()
	if *installs != 0 || len(agent.codes) != 2 || agent.codes[1] != "K7MP-2XQD" {
		t.Fatalf("installs %d, codes %v", *installs, agent.codes)
	}
}

func TestAWindowOpenedOnAJoinedMachineOnlyShowsTheAgentsProgress(t *testing.T) {
	agent := &fakeAgent{installed: true, paired: true}
	flow, _ := flowFor(agent, nil)
	changes := make(chan struct{}, 100)
	flow.Changed = func() { changes <- struct{}{} }
	if view := flow.View(); view.Action != ActionNone || view.CodeOpen {
		t.Fatalf("before the agent is read: %+v", view)
	}
	ctx, cancel := context.WithCancel(context.Background())
	go flow.Run(ctx)
	view := waitFor(t, flow, "joined", func(v View) bool { return v.Joined })
	cancel()
	// A paired machine wants no code: the code row is not shown.
	if view.Action != ActionNone || view.CodeOpen || view.CodeShown || !view.CanClose {
		t.Fatalf("view %+v", view)
	}
	flow.Submit(ctx, "B9QT-AK8C")
	if len(agent.codes) != 0 || len(changes) == 0 {
		t.Fatalf("codes %v, changes %d", agent.codes, len(changes))
	}
}

// An installed agent that does not answer (its service starting after a restart, restarted after a
// failure) is waited for: the window keeps its last answer and never offers the install again.
func TestAnInstalledAgentThatDoesNotAnswerIsWaitedFor(t *testing.T) {
	agent := &fakeAgent{}
	flow, installs := flowFor(agent, nil)
	flow.AgentInstalled = func() bool { return true }
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go flow.Run(ctx)

	view := waitFor(t, flow, "the agent is waited for", func(v View) bool { return v.Steps[0].Detail == AgentStarting })
	if view.Action != ActionNone || view.CodeOpen || view.Steps[0].State != Running {
		t.Fatalf("view %+v", view)
	}
	view = waitFor(t, flow, "the agent does not answer", func(v View) bool { return v.Steps[0].State == Failed })
	if view.Action != ActionNone || view.Steps[0].Detail != AgentNotAnswering {
		t.Fatalf("view %+v", view)
	}

	agent.mu.Lock()
	agent.installed, agent.paired = true, true
	agent.mu.Unlock()
	waitFor(t, flow, "joined", func(v View) bool { return v.Joined })
	agent.mu.Lock()
	agent.installed = false
	agent.mu.Unlock()
	view = waitFor(t, flow, "the agent stopped answering", func(v View) bool { return v.Steps[0].State == Failed })
	if view.Action != ActionNone || view.Joined || shown(view.Steps[1:]) != "enrolled:done size:done image:done created:done booting:done reporting:done" {
		t.Fatalf("the last answer is kept: %+v", view)
	}
	if *installs != 0 {
		t.Fatalf("installs %d", *installs)
	}
}

// A read that fails once changes nothing on screen.
func TestOneReadTheAgentMissesChangesNothing(t *testing.T) {
	agent := &fakeAgent{installed: true, paired: true}
	flow, _ := flowFor(agent, nil)
	flow.AgentInstalled = func() bool { return true }
	flow.Agent = &missOnce{fakeAgent: agent, after: 3}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go flow.Run(ctx)
	for deadline := time.Now().Add(2 * time.Second); ; {
		view := flow.View()
		if view.Action != ActionNone || view.CodeOpen {
			t.Fatalf("view %+v", view)
		}
		if flow.Agent.(*missOnce).done() && view.Joined {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("never joined past the miss: %+v", view)
		}
		time.Sleep(100 * time.Microsecond)
	}
}

// missOnce is the agent missing its read number after, once.
type missOnce struct {
	*fakeAgent
	reads, after int
}

func (m *missOnce) Snapshot(ctx context.Context) (*status.Snapshot, error) {
	m.mu.Lock()
	m.reads++
	miss := m.reads == m.after
	m.mu.Unlock()
	if miss {
		return nil, errors.New("timeout")
	}
	return m.fakeAgent.Snapshot(ctx)
}

func (m *missOnce) done() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.reads > m.after
}

// The window cannot close while a code is traded: Symphony may have taken it.
func TestAWindowCannotCloseWhileACodeIsTraded(t *testing.T) {
	agent := &fakeAgent{installed: true}
	flow, _ := flowFor(agent, nil)
	release := make(chan struct{})
	flow.Agent = &slowPair{fakeAgent: agent, release: release}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go flow.Run(ctx)
	waitFor(t, flow, "the code is asked for", func(v View) bool { return v.Action == ActionJoin })
	flow.Submit(ctx, "B9QT-AK8C")
	if view := flow.View(); view.CanClose || view.Steps[1].State != Running {
		t.Fatalf("while pairing: %+v", view)
	}
	close(release)
	waitFor(t, flow, "joined", func(v View) bool { return v.Joined && v.CanClose })
}

// slowPair is the agent holding a pairing until release is closed.
type slowPair struct {
	*fakeAgent
	release chan struct{}
}

func (s *slowPair) Pair(ctx context.Context, code string) error {
	<-s.release
	return s.fakeAgent.Pair(ctx, code)
}

// An agent whose build is not the one Symphony serves, or too old to name its build (no field the
// window needs), is out of date: Update installs the served one, with the code still to send.
func TestAnOutdatedAgentIsUpdated(t *testing.T) {
	for name, build := range map[string]string{"another build": "0b1c", "too old to say": ""} {
		t.Run(name, func(t *testing.T) {
			agent := &fakeAgent{installed: true, build: &build}
			flow, installs := flowFor(agent, nil)
			release := make(chan struct{})
			install := flow.Install
			flow.Install = func(ctx context.Context, report func(Event)) error {
				report(Event{Kind: EventDoing, Text: "Downloading the agent"})
				<-release
				return install(ctx, report)
			}
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			go flow.Run(ctx)

			view := waitFor(t, flow, "the update is offered", func(v View) bool { return v.Action == ActionUpdate })
			if view.Steps[0].State != Waiting || view.Steps[0].Detail != AgentOutOfDate || !view.CodeShown || !view.CodeOpen || len(agent.codes) != 0 {
				t.Fatalf("view %+v", view)
			}
			flow.Submit(ctx, "B9QT-AK8C")
			view = waitFor(t, flow, "updating", func(v View) bool { return v.Steps[0].Detail == AgentUpdating+": Downloading the agent" })
			if view.Steps[0].State != Running || view.CanClose {
				t.Fatalf("view %+v", view)
			}
			close(release)
			view = waitFor(t, flow, "joined", func(v View) bool { return v.Joined })
			if *installs != 1 || len(agent.codes) != 1 || view.CodeShown {
				t.Fatalf("installs %d, codes %v, view %+v", *installs, agent.codes, view)
			}
		})
	}
}

// Until Symphony says which build it serves, an agent that names its build is taken as it is.
func TestAnAgentIsTakenAsItIsUntilSymphonySaysWhichBuildItServes(t *testing.T) {
	other := "0b1c"
	agent := &fakeAgent{installed: true, paired: true, build: &other}
	flow, _ := flowFor(agent, nil)
	served := make(chan string, 1)
	flow.ServedDigest = func(context.Context) (string, error) {
		select {
		case digest := <-served:
			return digest, nil
		default:
			return "", errors.New("Symphony is unreachable")
		}
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go flow.Run(ctx)
	waitFor(t, flow, "joined", func(v View) bool { return v.Joined })
	served <- servedBuild
	waitFor(t, flow, "the update is offered", func(v View) bool { return v.Action == ActionUpdate && !v.CodeShown })
}

// Symphony is asked which build it serves at every read and after each install: an agent of the
// build Symphony served when the window opened is offered the update once Symphony serves another,
// and the update puts that one in place, offered no more.
func TestTheBuildSymphonyServesIsAskedAgainWhileTheWindowIsOpen(t *testing.T) {
	first := "1111111111111111111111111111111111111111111111111111111111111111"
	agent := &fakeAgent{installed: true, paired: true, build: &first}
	flow, installs := flowFor(agent, nil)
	var mu sync.Mutex
	served := first
	flow.ServedDigest = func(context.Context) (string, error) {
		mu.Lock()
		defer mu.Unlock()
		return served, nil
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go flow.Run(ctx)
	waitFor(t, flow, "joined", func(v View) bool { return v.Joined })

	mu.Lock()
	served = servedBuild
	mu.Unlock()
	waitFor(t, flow, "the update is offered", func(v View) bool { return v.Action == ActionUpdate })
	flow.Submit(ctx, "")
	view := waitFor(t, flow, "joined again", func(v View) bool { return v.Joined })
	time.Sleep(20 * time.Millisecond)
	if view = flow.View(); *installs != 1 || view.Action != ActionNone || !view.Joined {
		t.Fatalf("installs %d, view %+v", *installs, view)
	}
}

// After an install, Symphony is asked again before the agent is judged: a build Symphony began
// serving during the install is not taken for an outdated agent, though no read came between.
func TestAnInstallAsksSymphonyWhichBuildItServesBeforeJudgingTheAgent(t *testing.T) {
	tooOld := ""
	agent := &fakeAgent{installed: true, paired: true, build: &tooOld}
	flow, installs := flowFor(agent, nil)
	flow.Every = time.Hour
	var mu sync.Mutex
	served := "1111111111111111111111111111111111111111111111111111111111111111"
	flow.ServedDigest = func(context.Context) (string, error) {
		mu.Lock()
		defer mu.Unlock()
		return served, nil
	}
	install := flow.Install
	flow.Install = func(ctx context.Context, report func(Event)) error {
		mu.Lock()
		served = servedBuild
		mu.Unlock()
		return install(ctx, report)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go flow.Run(ctx)
	waitFor(t, flow, "the update is offered", func(v View) bool { return v.Action == ActionUpdate })
	flow.Submit(ctx, "")
	view := waitFor(t, flow, "joined", func(v View) bool { return v.Joined })
	if *installs != 1 || view.Action != ActionNone {
		t.Fatalf("installs %d, view %+v", *installs, view)
	}
}

// An update needs no code, even while the outdated agent waits for one; a code typed is checked
// and sent once the updated agent waits for it.
func TestAnUpdateNeedsNoCode(t *testing.T) {
	tooOld := ""
	agent := &fakeAgent{installed: true, build: &tooOld}
	flow, installs := flowFor(agent, nil)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go flow.Run(ctx)
	waitFor(t, flow, "the update is offered", func(v View) bool { return v.Action == ActionUpdate && v.CodeOpen })
	flow.Submit(ctx, "not a code")
	if view := flow.View(); view.CodeProblem == "" || *installs != 0 {
		t.Fatalf("installs %d, view %+v", *installs, view)
	}
	flow.Submit(ctx, "  ")
	view := waitFor(t, flow, "updated, waiting for a code", func(v View) bool { return v.Action == ActionJoin })
	if *installs != 1 || len(agent.codes) != 0 || !view.CodeShown || view.CodeProblem != "" {
		t.Fatalf("installs %d, codes %v, view %+v", *installs, agent.codes, view)
	}
}

// manualClock is a clock the test moves.
type manualClock struct{ now time.Time }

func (c *manualClock) Now() time.Time { return c.now }

// silentFlow is a flow over an installed agent that does not answer, on a clock the test moves;
// reads are taken one at a time with flow.read.
func silentFlow() (*Flow, *fakeAgent, *manualClock, *int) {
	agent := &fakeAgent{}
	flow, installs := flowFor(agent, nil)
	flow.AgentInstalled = func() bool { return true }
	clock := &manualClock{now: time.Date(2026, 12, 8, 10, 0, 0, 0, time.UTC)}
	flow.Now = clock.Now
	return flow, agent, clock, installs
}

func readSilent(flow *Flow, clock *manualClock, reads int) {
	for i := 0; i < reads; i++ {
		flow.read(context.Background())
		clock.now = clock.now.Add(time.Second)
	}
}

func TestASilentAgentWithinTheBoundIsWaitedFor(t *testing.T) {
	flow, _, clock, _ := silentFlow()
	readSilent(flow, clock, 20)
	view := flow.View()
	if view.Action != ActionNone || view.Steps[0].Detail != AgentNotAnswering {
		t.Fatalf("view %+v", view)
	}
}

func TestASilentAgentPastTheBoundOffersTheInstallAgain(t *testing.T) {
	flow, _, clock, _ := silentFlow()
	readSilent(flow, clock, 31)
	view := flow.View()
	if view.Action != ActionInstallAgain || view.CodeOpen || view.Steps[0].State != Failed || view.Steps[0].Detail != AgentNotRunning {
		t.Fatalf("view %+v", view)
	}
}

func TestAnAgentThatAnswersAgainBringsTheNormalViewBack(t *testing.T) {
	flow, agent, clock, _ := silentFlow()
	readSilent(flow, clock, 31)
	agent.mu.Lock()
	agent.installed, agent.paired = true, true
	agent.mu.Unlock()
	flow.read(context.Background())
	view := flow.View()
	if view.Action != ActionNone || !view.Joined {
		t.Fatalf("view %+v", view)
	}
	// A new silence starts its bound over.
	agent.mu.Lock()
	agent.installed = false
	agent.mu.Unlock()
	readSilent(flow, clock, 20)
	if view := flow.View(); view.Action != ActionNone {
		t.Fatalf("view %+v", view)
	}
}

func TestTheInstallAgainRunsTheInstall(t *testing.T) {
	flow, agent, clock, installs := silentFlow()
	readSilent(flow, clock, 31)
	ctx := context.Background()
	flow.Submit(ctx, "")
	view := waitFor(t, flow, "the install ran and the agent answers", func(v View) bool { return v.Action != ActionInstallAgain && v.CanClose && v.Steps[0].State == Done })
	if *installs != 1 || view.Steps[0].Detail != "" {
		t.Fatalf("installs %d, view %+v", *installs, view)
	}
	agent.mu.Lock()
	defer agent.mu.Unlock()
	if !agent.installed {
		t.Fatal("the agent was not put in place")
	}
}

func TestAFailedInstallAgainShowsItsErrorWithRetryForAnAgentThatAnsweredBefore(t *testing.T) {
	agent := &fakeAgent{installed: true, paired: true}
	flow, installs := flowFor(agent, errors.New("The agent did not start."))
	flow.AgentInstalled = func() bool { return true }
	clock := &manualClock{now: time.Date(2026, 12, 8, 10, 0, 0, 0, time.UTC)}
	flow.Now = clock.Now
	flow.read(context.Background())
	agent.mu.Lock()
	agent.installed = false
	agent.mu.Unlock()
	readSilent(flow, clock, 31)
	if view := flow.View(); view.Action != ActionInstallAgain {
		t.Fatalf("view %+v", view)
	}
	flow.Submit(context.Background(), "")
	waitFor(t, flow, "the install ended", func(v View) bool { return v.CanClose })
	flow.read(context.Background())
	view := flow.View()
	if view.Action != ActionRetry || view.Steps[0].Detail != "The agent did not start." || *installs != 1 {
		t.Fatalf("installs %d, view %+v", *installs, view)
	}
}

func TestInstallingAgainASilentAgentIsNotCalledUpdating(t *testing.T) {
	agent := &fakeAgent{installed: true, paired: true}
	flow, _ := flowFor(agent, nil)
	flow.AgentInstalled = func() bool { return true }
	clock := &manualClock{now: time.Date(2026, 12, 8, 10, 0, 0, 0, time.UTC)}
	flow.Now = clock.Now
	release := make(chan struct{})
	install := flow.Install
	flow.Install = func(ctx context.Context, report func(Event)) error {
		<-release
		return install(ctx, report)
	}
	flow.read(context.Background())
	agent.mu.Lock()
	agent.installed = false
	agent.mu.Unlock()
	readSilent(flow, clock, 31)
	flow.Submit(context.Background(), "")
	view := flow.View()
	if view.Action != ActionNone || view.CanClose || view.Steps[0].State != Running || strings.Contains(view.Steps[0].Detail, AgentUpdating) {
		t.Fatalf("view %+v", view)
	}
	// A read while the install runs does not bring the action back.
	flow.read(context.Background())
	if view := flow.View(); view.Action != ActionNone {
		t.Fatalf("view %+v", view)
	}
	close(release)
	waitFor(t, flow, "done", func(v View) bool { return v.CanClose })
}

func TestTheInstallAgainIsNotOfferedWhilePairing(t *testing.T) {
	flow, _, clock, _ := silentFlow()
	readSilent(flow, clock, 31)
	flow.mu.Lock()
	flow.local.Pairing = true
	flow.mu.Unlock()
	if view := flow.View(); view.Action != ActionNone || view.CanClose {
		t.Fatalf("view %+v", view)
	}
}
