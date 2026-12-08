package installui

import (
	"context"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/status"
)

// Agent is the installed agent as the window reads it (AgentPage).
type Agent interface {
	Snapshot(ctx context.Context) (*status.Snapshot, error)
	Pair(ctx context.Context, code string) error
}

// Installer runs the install as administrator, telling report its events, until it ends: nil when
// it finished.
type Installer func(ctx context.Context, report func(Event)) error

// Flow is the install window's state and what it does: it installs the agent when none answers,
// sends the code once the agent waits for one, and otherwise shows the agent's own progress, read
// every Every. The window may close at any time: the agent goes on, and a window opened later shows
// where it is.
type Flow struct {
	Agent   Agent
	Install Installer
	// Installed runs after an install that finished: the tray icon, as the person.
	Installed func()
	Every     time.Duration
	// Changed is called, from any goroutine, when View changes.
	Changed func()

	mu          sync.Mutex
	checked     bool
	local       Local
	agent       *status.Snapshot
	code        string
	codeProblem string
	restart     bool
}

// Action is the window's main button.
type Action string

// The window's actions.
const (
	ActionNone    Action = ""
	ActionInstall Action = "Install"
	ActionJoin    Action = "Join"
	ActionRetry   Action = "Retry"
)

// View is what the window shows now.
type View struct {
	Steps []Step
	// CodeOpen: the code field takes a code (before pairing, while nothing runs).
	CodeOpen    bool
	CodeProblem string
	Action      Action
	// CanClose: closing would leave nothing half done (not during the elevated install).
	CanClose bool
	Joined   bool
	// RestartNeeded: Windows must restart before Hyper-V runs.
	RestartNeeded bool
}

// Run reads the agent's status every Every until ctx ends, sending the typed code once the agent
// waits for one.
func (f *Flow) Run(ctx context.Context) {
	for {
		agent, err := f.Agent.Snapshot(ctx)
		if err != nil {
			agent = nil
		}
		f.mu.Lock()
		f.checked, f.agent = true, agent
		pair := agent != nil && agent.WaitingForPairing && f.code != "" && !f.local.Pairing && f.local.PairError == "" && !f.local.Installing
		if pair {
			f.local.Pairing = true
		}
		code := f.code
		f.mu.Unlock()
		f.changed()
		if pair {
			go f.pair(ctx, code)
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(f.Every):
		}
	}
}

// Submit is the main button with the code field's text: the code is checked, then the agent is
// installed when none answers, or the code sent when the agent waits for one.
func (f *Flow) Submit(ctx context.Context, text string) {
	f.mu.Lock()
	view := f.view()
	if view.Action == ActionNone {
		f.mu.Unlock()
		return
	}
	needsCode := view.CodeOpen
	if needsCode {
		code, err := ParseCode(text)
		if err != nil {
			f.codeProblem = err.Error()
			f.mu.Unlock()
			f.changed()
			return
		}
		f.code, f.codeProblem = code, ""
	}
	f.local.PairError = ""
	install := f.agent == nil
	if install {
		f.local = Local{Installing: true}
	} else if f.agent.WaitingForPairing {
		f.local.Pairing = true
	}
	code := f.code
	f.mu.Unlock()
	f.changed()
	switch {
	case install:
		go f.install(ctx)
	case code != "":
		go f.pair(ctx, code)
	}
}

func (f *Flow) install(ctx context.Context) {
	err := f.Install(ctx, func(event Event) {
		f.mu.Lock()
		switch event.Kind {
		case EventDoing:
			f.local.InstallDoing = event.Text
		case EventRestart:
			f.restart = true
		}
		f.mu.Unlock()
		f.changed()
	})
	if err == nil && f.Installed != nil {
		f.Installed()
	}
	var agent *status.Snapshot
	if err == nil {
		agent, _ = f.Agent.Snapshot(ctx)
	}
	f.mu.Lock()
	f.local.Installing, f.local.InstallDoing = false, ""
	if err != nil {
		f.local.InstallError = err.Error()
	}
	if agent != nil {
		f.agent = agent
	}
	pair := agent != nil && agent.WaitingForPairing && f.code != ""
	if pair {
		f.local.Pairing = true
	}
	code := f.code
	f.mu.Unlock()
	f.changed()
	if pair {
		f.pair(ctx, code)
	}
}

func (f *Flow) pair(ctx context.Context, code string) {
	err := f.Agent.Pair(ctx, code)
	agent, _ := f.Agent.Snapshot(ctx)
	f.mu.Lock()
	f.local.Pairing = false
	if err != nil {
		f.local.PairError = plainError(err)
	}
	if agent != nil {
		f.agent = agent
	}
	f.mu.Unlock()
	f.changed()
}

// View is the window now.
func (f *Flow) View() View {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.view()
}

func (f *Flow) view() View {
	view := View{Steps: Steps(f.local, f.agent), CodeProblem: f.codeProblem, RestartNeeded: f.restart, CanClose: !f.local.Installing}
	view.Joined = Joined(view.Steps)
	switch {
	case !f.checked || f.local.Installing || f.local.Pairing:
	case f.agent == nil && f.local.InstallError != "":
		view.Action, view.CodeOpen = ActionRetry, true
	case f.agent == nil:
		view.Action, view.CodeOpen = ActionInstall, true
	case f.agent.WaitingForPairing && f.local.PairError != "":
		view.Action, view.CodeOpen = ActionRetry, true
	case f.agent.WaitingForPairing:
		view.Action, view.CodeOpen = ActionJoin, true
	}
	return view
}

func (f *Flow) changed() {
	if f.Changed != nil {
		f.Changed()
	}
}
