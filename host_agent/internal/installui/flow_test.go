package installui

import (
	"context"
	"errors"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/status"
)

// fakeAgent is the installed agent: none until installed, waiting for a code until paired.
type fakeAgent struct {
	mu        sync.Mutex
	installed bool
	paired    bool
	codes     []string
	refuse    error
}

func (a *fakeAgent) Snapshot(context.Context) (*status.Snapshot, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if !a.installed {
		return nil, errors.New("connection refused")
	}
	snapshot := &status.Snapshot{WaitingForPairing: !a.paired}
	if a.paired {
		snapshot.Settings = &channel.VMSettings{Current: &chosen}
		snapshot.VM = status.VM{Exists: true, State: "Running", GuestReachable: true}
		snapshot.HostVM = &status.HostVM{LastReportedAt: "2026-12-08T10:00:00Z"}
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
		Agent: agent,
		Every: time.Millisecond,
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
			agent.installed = true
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
	flow.Installed = func() { trayStarted <- struct{}{} }
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go flow.Run(ctx)

	view := waitFor(t, flow, "the install is offered", func(v View) bool { return v.Action == ActionInstall })
	if !view.CodeOpen || !view.CanClose {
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
	if view.Action != ActionNone || view.CodeOpen || !view.CanClose {
		t.Fatalf("view %+v", view)
	}
	flow.Submit(ctx, "B9QT-AK8C")
	if len(agent.codes) != 0 || len(changes) == 0 {
		t.Fatalf("codes %v, changes %d", agent.codes, len(changes))
	}
}
