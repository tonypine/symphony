package installui

import (
	"fmt"

	"github.com/tonypine/symphony/host_agent/internal/hostvm"
	"github.com/tonypine/symphony/host_agent/internal/hyperv"
	"github.com/tonypine/symphony/host_agent/internal/status"
)

// State is where a step is.
type State int

// The states of a step.
const (
	Pending State = iota
	// Waiting: the step waits for the person (a code, a VM size).
	Waiting
	Running
	Done
	Failed
)

// Word is the state as the window says it beside the step.
func (s State) Word() string {
	return [...]string{"Pending", "Your move", "Working", "Done", "Failed"}[s]
}

// The steps of joining, in order.
const (
	StepAgent     = "agent"
	StepEnrolled  = "enrolled"
	StepSize      = "size"
	StepImage     = "image"
	StepCreated   = "created"
	StepBooting   = "booting"
	StepReporting = "reporting"
)

var stepTitles = []struct{ id, title string }{
	{StepAgent, "Agent installed"},
	{StepEnrolled, "Machine enrolled"},
	{StepSize, "VM size chosen"},
	{StepImage, "Host VM image"},
	{StepCreated, "VM created"},
	{StepBooting, "VM booting"},
	{StepReporting, "Host agent reporting"},
}

// Step is one row of the window: its title, its state and one line beside it (a percentage, a
// wait, an error).
type Step struct {
	ID     string
	Title  string
	State  State
	Detail string
}

// Local is what the window itself knows: the elevated install it started, the code it sent, and
// whether the agent is installed and answers. Everything after the install is the agent's own state.
type Local struct {
	Installing   bool
	InstallDoing string
	InstallError string
	Pairing      bool
	PairError    string
	// AgentInstalled: the agent's service exists, whether it answers or not.
	AgentInstalled bool
	// AgentSilent: the installed agent has not answered for a while.
	AgentSilent bool
	// AgentStuck: the installed agent has been silent so long that its service is not just
	// starting.
	AgentStuck bool
	// AgentOutdated: the agent's build is not the one Symphony serves, or it is too old to say.
	AgentOutdated bool
	// Updating: the install runs over an agent that was out of date.
	Updating bool
}

// Texts the steps show while they wait for the person.
const (
	WaitingForCode = "Type the code from Symphony"
	WaitingForSize = "Choose VM size in Symphony"
)

// SizeAsking is the size step while the agent has not yet heard Symphony's settings (just started,
// or Symphony not reached yet): it asks the person nothing until Symphony says none is chosen.
const SizeAsking = "Asking Symphony"

// Texts the agent's step shows while the installed agent does not answer.
const (
	AgentStarting     = "Starting"
	AgentNotAnswering = "Not answering. Restart Windows if it stays so."
	AgentNotRunning   = "The agent is installed but not running or not answering."
	AgentOutOfDate    = "Agent out of date"
	AgentUpdating     = "Updating"
)

// Steps is every step of joining, from what the window did (local) and the agent's status page
// (agent: its last answer, nil before one). Each step after the install is read from the agent,
// which does the work; a step is done only when the agent says so, and the last only once the agent
// says the host VM's own agent has reported to Symphony since the VM was made.
func Steps(local Local, agent *status.Snapshot) []Step {
	steps := make([]Step, len(stepTitles))
	for i, s := range stepTitles {
		steps[i] = Step{ID: s.id, Title: s.title}
	}
	set := func(id string, state State, detail string) {
		for i := range steps {
			if steps[i].ID == id {
				steps[i].State, steps[i].Detail = state, detail
			}
		}
	}

	switch {
	case local.Installing && local.Updating:
		detail := AgentUpdating
		if local.InstallDoing != "" {
			detail += ": " + local.InstallDoing
		}
		set(StepAgent, Running, detail)
		return steps
	case local.Installing:
		set(StepAgent, Running, local.InstallDoing)
		return steps
	case local.AgentOutdated && local.InstallError != "":
		set(StepAgent, Failed, local.InstallError)
		return steps
	case local.AgentOutdated:
		// What an out-of-date agent says of the rest is not read: it may lack what the steps need.
		set(StepAgent, Waiting, AgentOutOfDate)
		return steps
	case local.AgentStuck && local.InstallError != "":
		// The install over a silent agent failed: why, before "not running".
		set(StepAgent, Failed, local.InstallError)
		return steps
	case agent == nil && local.InstallError != "":
		set(StepAgent, Failed, local.InstallError)
		return steps
	case agent == nil && local.AgentInstalled && local.AgentStuck:
		set(StepAgent, Failed, AgentNotRunning)
		return steps
	case agent == nil && local.AgentInstalled && local.AgentSilent:
		set(StepAgent, Failed, AgentNotAnswering)
		return steps
	case agent == nil && local.AgentInstalled:
		set(StepAgent, Running, AgentStarting)
		return steps
	case agent == nil:
		return steps
	}
	set(StepAgent, Done, "")
	// An agent that stopped answering is shown with its last answer, its own step failed.
	defer func() {
		switch {
		case local.AgentStuck:
			set(StepAgent, Failed, AgentNotRunning)
		case local.AgentSilent:
			set(StepAgent, Failed, AgentNotAnswering)
		}
	}()

	switch {
	case !agent.WaitingForPairing:
		set(StepEnrolled, Done, "")
	case local.Pairing:
		set(StepEnrolled, Running, "")
		return steps
	case local.PairError != "":
		set(StepEnrolled, Failed, local.PairError)
		return steps
	default:
		set(StepEnrolled, Waiting, WaitingForCode)
		return steps
	}

	stage := agent.VMStage
	// A VM made for another pairing, or never finished, is none of this machine's.
	ours := agent.VM.Exists && agent.VM.State != status.ForeignVM && agent.VM.State != status.UnfinishedVM
	switch {
	case ours || stage != nil:
	case agent.Settings == nil:
		set(StepSize, Running, SizeAsking)
		return steps
	case agent.Settings.Current == nil:
		set(StepSize, Waiting, WaitingForSize)
		return steps
	}
	set(StepSize, Done, "")

	switch {
	case stage != nil && stage.Name == hyperv.StageCreate:
		set(StepImage, Done, "")
		set(StepCreated, Running, "")
	case stage != nil && stage.Name == hostvm.StageSetUp:
		set(StepImage, Done, "")
		set(StepCreated, Running, "Installing its programs: up to an hour, the first time only")
	case stage != nil:
		set(StepImage, Running, percent(stage))
	case !ours:
		// Settings chosen, no VM of its own yet: the agent is about to make one.
		set(StepImage, Running, "")
	default:
		set(StepImage, Done, "")
		set(StepCreated, Done, "")
		symphonySays := hostStatus(agent)
		switch {
		case agent.VM.State != "" && agent.VM.State != "Running":
			set(StepBooting, Running, "VM "+agent.VM.State)
		case agent.HostVMReported && symphonySays == "":
			set(StepBooting, Done, "")
			set(StepReporting, Done, "")
		case agent.HostVMReported || agent.VM.GuestReachable:
			set(StepBooting, Done, "")
			set(StepReporting, Running, symphonySays)
		default:
			set(StepBooting, Running, "")
		}
	}

	// The agent tries again by itself; until then its error is on the step it stopped at.
	if agent.VMError != "" {
		for i := range steps {
			if steps[i].State != Done {
				steps[i].State, steps[i].Detail = Failed, agent.VMError
				break
			}
		}
	}
	return steps
}

// percent is how much of the image has downloaded, when the agent knows its size.
func percent(stage *status.VMStage) string {
	if stage.Name != hyperv.StageImage || stage.Total <= 0 {
		return ""
	}
	return fmt.Sprintf("%d%%", stage.Done*100/stage.Total)
}

// hostStatus is what Symphony says of the host VM beside its heartbeat ("Restarting host"), empty
// when nothing is wrong.
func hostStatus(agent *status.Snapshot) string {
	if agent.HostVM != nil {
		return agent.HostVM.Status
	}
	return ""
}

// Joined is whether every step is done: the host VM's agent reports to Symphony.
func Joined(steps []Step) bool {
	for _, step := range steps {
		if step.State != Done {
			return false
		}
	}
	return len(steps) > 0
}
