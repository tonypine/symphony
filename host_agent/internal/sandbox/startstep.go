package sandbox

import "context"

// The setup steps of a run's start, as a person reads them, in the order the agent goes through
// them. A runtime the sandbox needs is filled in a step of its own (InstallStep).
const (
	StepDownloadRunner = "Download the runner"
	StepGetClaudeCode  = "Get Claude Code"
	StepPullCredential = "Get the pull credential"
	StepPullImage      = "Pull the run image"
	StepGetUIAdapter   = "Get the UI adapter"
	StepCreateSandbox  = "Create the sandbox"
	StepStartRunner    = "Start the runner"
)

// InstallStep is the setup step that fills runtime name at version into the host's runtime cache.
func InstallStep(name, version string) string { return "Install " + name + " " + version }

// SetupSteps is told the setup steps of a run's start as the agent and its driver go through them:
// a step begins and ends (done, or failed with err), is skipped because its result is cached, or
// moves on (bytes done of bytes total, when the step can tell).
type SetupSteps interface {
	Begin(step string)
	End(step string, err error)
	Cached(step string)
	Progress(step string, done, total int64)
}

type setupStepsKey struct{}

// WithSetupSteps is ctx carrying steps: what a driver does for a run's start tells it its steps
// (BeginStep, CachedStep, StepProgress).
func WithSetupSteps(ctx context.Context, steps SetupSteps) context.Context {
	return context.WithValue(ctx, setupStepsKey{}, steps)
}

func setupSteps(ctx context.Context) SetupSteps {
	steps, _ := ctx.Value(setupStepsKey{}).(SetupSteps)
	return steps
}

// BeginStep tells the start ctx carries (WithSetupSteps) that step began, and answers what ends
// it: done on a nil error, else failed with the error. ctx carrying none is told nothing.
func BeginStep(ctx context.Context, step string) func(err error) {
	steps := setupSteps(ctx)
	if steps == nil {
		return func(error) {}
	}
	steps.Begin(step)
	return func(err error) { steps.End(step, err) }
}

// CachedStep tells the start ctx carries that step was skipped: its result is cached.
func CachedStep(ctx context.Context, step string) {
	if steps := setupSteps(ctx); steps != nil {
		steps.Cached(step)
	}
}

// StepProgress tells the start ctx carries how far step got: done of total bytes.
func StepProgress(ctx context.Context, step string, done, total int64) {
	if steps := setupSteps(ctx); steps != nil {
		steps.Progress(step, done, total)
	}
}
