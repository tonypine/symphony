package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/apply"
	"github.com/tonypine/symphony/host_agent/internal/capacity"
	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/githubrunner"
	"github.com/tonypine/symphony/host_agent/internal/hostcommand"
	"github.com/tonypine/symphony/host_agent/internal/selfupdate"
	"github.com/tonypine/symphony/host_agent/internal/vmsession"
)

// commandAgentUpdate is Symphony asking the agent to run another build: the one it serves for the
// agent's architecture, whose SHA-256 the command carries.
const commandAgentUpdate = "agent.update"

// updateCommand is what agent.update carries beside its type.
type updateCommand struct {
	Arch   string `json:"arch"`
	SHA256 string `json:"sha256"`
	// WaitingRuns are the runs whose runner waits on a person's answer: paused, not running, so
	// their sandboxes do not hold the update. The new agent sets them up again (Restore), and the
	// answer reaches the runner after it.
	WaitingRuns []string `json:"waiting_runs"`
}

// Update carries out agent.update: it holds the agent's work (hold: no run going, none started
// from then on; declined when the agent is busy), downloads the build from Symphony, checks its
// SHA-256 and swaps the agent's program for it (selfupdate.Install), then ends a person's open sessions
// (vmsession.Sessions.EndForUpdate). Once Symphony has the ack, the
// agent exits for its supervisor to start the new build (restartAfterUpdate). A command for another
// architecture, a download that fails or does not match, is declined, and the hold released; one
// for the build the agent runs is accepted and changes nothing.
func (a *Agent) Update(ctx context.Context, command commands.Command, hold func(context.Context, []string) error, release func()) error {
	var fields updateCommand
	if err := json.Unmarshal(command.Data, &fields); err != nil || fields.Arch == "" || fields.SHA256 == "" {
		return commands.Decline("agent.update carries no architecture or no SHA-256")
	}
	if fields.Arch != selfupdate.Arch() {
		return commands.Decline(fmt.Sprintf("this agent runs on %s, not %s", selfupdate.Arch(), fields.Arch))
	}
	if fields.SHA256 == a.Digest || a.updateInstalled.Load() {
		return nil
	}
	if a.Executable == "" {
		return commands.Decline("the agent does not know its own program's path")
	}
	if err := a.spares(ctx); err != nil {
		a.Log.Printf("agent.update from=%s to=%s outcome=declined reason=%q", a.Digest, fields.SHA256, err.Error())
		return commands.Decline(err.Error())
	}
	if err := hold(ctx, fields.WaitingRuns); err != nil {
		a.Log.Printf("agent.update from=%s to=%s outcome=declined reason=%q", a.Digest, fields.SHA256, err.Error())
		return err
	}
	fetch := func(ctx context.Context, out io.Writer) error { return a.client.AgentBinary(ctx, fields.Arch, out) }
	if err := selfupdate.Install(ctx, a.Executable, fields.SHA256, fetch); err != nil {
		release()
		if ctx.Err() != nil {
			// The agent's own stop cut it short: refused, it comes again at the next start.
			return err
		}
		a.Log.Printf("agent.update from=%s to=%s outcome=declined reason=%q", a.Digest, fields.SHA256, err.Error())
		return commands.Decline(err.Error())
	}
	a.updateInstalled.Store(true)
	// Only now that the new build is in place: an install that fails leaves a person's sessions open.
	a.vmSessions.EndForUpdate()
	a.Log.Printf("agent.update from=%s to=%s outcome=installed: the agent exits once Symphony has the ack", a.Digest, fields.SHA256)
	if a.Board != nil {
		a.Board.Record("Installed the agent's new build", "It starts once this agent exits.")
	}
	return nil
}

// restartAfterUpdate is the command stream's Answered: once Symphony has the ack of an update the
// agent installed, the agent exits for its supervisor to start the new build.
func (a *Agent) restartAfterUpdate(command commands.Command, outcome error) {
	if command.Type != commandAgentUpdate || outcome != nil || !a.updateInstalled.Load() {
		return
	}
	a.Log.Printf("agent.update: exiting for the new build")
	exit := a.Exit
	if exit == nil {
		exit = os.Exit
	}
	exit(selfupdate.ExitCode)
}

// reportTaken is told that Symphony took one of the agent's reports: one of the two things a new
// build's trial waits for (commitUpdate).
func (a *Agent) reportTaken() {
	a.reportWasTaken.Store(true)
	a.commitUpdate()
}

// commandStreamHeard is the command stream's Connected: a session of it heard from Symphony, the
// other thing a new build's trial waits for (commitUpdate).
func (a *Agent) commandStreamHeard() {
	a.commandStreamWasHeard.Store(true)
	a.commitUpdate()
}

// commitUpdate ends the trial of a new build once, since it started, Symphony took one of its
// reports and its command stream heard from Symphony, the only way an agent.update reaches it: the
// old program is not needed to roll back to any more (selfupdate.Commit). A build whose stream is
// broken stays on trial, and its supervisor's restarts roll it back.
func (a *Agent) commitUpdate() {
	if !a.OnTrial || !a.reportWasTaken.Load() || !a.commandStreamWasHeard.Load() {
		return
	}
	a.commitOnce.Do(func() {
		a.trialEnded.Store(true)
		if err := selfupdate.Commit(a.Executable); err != nil {
			a.Log.Printf("agent.update: ending the new build's trial: %v", err)
			return
		}
		a.Log.Printf("agent.update outcome=committed build=%s", a.Digest)
	})
}

// watchTrial exits a new build whose trial has not ended within its TrialTimeout (a report never
// taken, a command stream that never heard from Symphony), for its supervisor to start it again:
// past selfupdate.MaxStarts, that start puts the old program back (selfupdate.Settle).
func (a *Agent) watchTrial(ctx context.Context) {
	if !a.OnTrial {
		return
	}
	timeout := a.TrialTimeout
	if timeout == 0 {
		timeout = selfupdate.TrialTimeout
	}
	select {
	case <-ctx.Done():
		return
	case <-time.After(timeout):
	}
	if a.trialEnded.Load() {
		return
	}
	a.Log.Printf("agent.update: the new build's trial did not end within %s: exiting, to be started again", timeout)
	exit := a.Exit
	if exit == nil {
		exit = os.Exit
	}
	exit(selfupdate.ExitCode)
}

// handleHostCommand takes one command of a host's stream: agent.update, held while a run is going
// (Runs.HoldForUpdate) or a person's command (hostcommand.Runner.HoldForUpdate), agent.address
// (MoveAddress), host.command (hostcommand.Runner.Start), data.copy (apply.DataCopier.Start), what concerns the host's environments
// (environments.go), or a run's command (Runs.Handle).
func (a *Agent) handleHostCommand(ctx context.Context, command commands.Command) error {
	switch command.Type {
	case commandAgentUpdate:
		return a.Update(ctx, command, a.holdForUpdate, a.releaseUpdateHold)
	case commandAgentAddress:
		return a.MoveAddress(command)
	case commandEnvironmentsChanged:
		a.askPass()
		return nil
	case commandReadProjects, commandReadPasswords:
		return a.read(ctx, command)
	case apply.CopyType:
		if a.EnvironmentsOff {
			return commands.Decline("environments are off on this host")
		}
		return a.dataCopier.Start(ctx, command)
	case githubrunner.StartType, githubrunner.StopType:
		if a.githubRunners == nil {
			return commands.Decline("this host runs no GitHub jobs")
		}
		a.hearLimits(command)
		return a.githubRunners.Handle(ctx, command)
	case vmsession.Type:
		return a.vmSessions.Start(ctx, command)
	case hostcommand.Type:
		if !hostcommand.Supported {
			return commands.Decline("only a Linux host takes a person's commands from Symphony")
		}
		return a.hostCommands.Start(ctx, command)
	}
	return a.runs.Handle(ctx, command)
}

// hearLimits takes the host's limits as command, a start of a GitHub runner, says they are now: the job is sized by them, and
// the agent's last report may have come before. A Symphony that sends none with it leaves them as they are.
func (a *Agent) hearLimits(command commands.Command) {
	var said struct {
		VMLimits *capacity.Limits `json:"vm_limits"`
	}
	if err := json.Unmarshal(command.Data, &said); err == nil && said.VMLimits != nil {
		a.runs.SetLimits(said.VMLimits)
	}
}

// holdForUpdate holds the host's work for the update: its runs, the commands a person gives it and the copies of sites'
// data. The runs in waiting wait on a person's answer and do not hold it. The sessions a person has open are held last,
// once nothing else held the update off: none opens, and those open end only once the new build is installed (Update).
func (a *Agent) holdForUpdate(ctx context.Context, waiting []string) error {
	if err := a.hostCommands.HoldForUpdate(); err != nil {
		return err
	}
	if err := a.dataCopier.HoldForUpdate(); err != nil {
		a.hostCommands.ReleaseUpdateHold()
		return err
	}
	if a.githubRunners != nil {
		if err := a.githubRunners.HoldForUpdate(ctx); err != nil {
			a.hostCommands.ReleaseUpdateHold()
			a.dataCopier.ReleaseUpdateHold()
			return err
		}
	}
	if err := a.runs.HoldForUpdate(ctx, waiting); err != nil {
		if a.githubRunners != nil {
			a.githubRunners.ReleaseUpdateHold()
		}
		a.hostCommands.ReleaseUpdateHold()
		a.dataCopier.ReleaseUpdateHold()
		return err
	}
	return a.vmSessions.HoldForUpdate()
}

func (a *Agent) releaseUpdateHold() {
	a.vmSessions.ReleaseUpdateHold()
	a.hostCommands.ReleaseUpdateHold()
	a.dataCopier.ReleaseUpdateHold()
	a.runs.ReleaseUpdateHold()
	if a.githubRunners != nil {
		a.githubRunners.ReleaseUpdateHold()
	}
}
