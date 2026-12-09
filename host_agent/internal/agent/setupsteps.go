package agent

import (
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// ProgressInterval is how often a step's progress (an image pull's bytes) is reported at most: a
// step's beginning and end are reported at once.
const ProgressInterval = time.Second

// runSetup is what the agent knows of one run's setup steps: the steps, whether the run's start
// ended, and which change of them the last report carried, so they are kept until a report carried
// them whole once the start ended.
type runSetup struct {
	steps      []manifest.SetupStep
	ended      bool
	version    int
	reported   int
	progressAt time.Time
}

// runSteps are the setup steps of run runID (sandbox.SetupSteps): each change is told to Changed,
// which reports the host at once, and a step's progress at most every ProgressInterval.
type runSteps struct {
	runs  *Runs
	runID string
}

func (s runSteps) Begin(step string) {
	s.runs.changeSetup(s.runID, func(setup *runSetup, now string) bool {
		setup.steps = append(setup.steps, manifest.SetupStep{Step: step, State: manifest.StepRunning, StartedAt: now})
		return true
	})
}

func (s runSteps) End(step string, err error) {
	s.runs.changeSetup(s.runID, func(setup *runSetup, now string) bool {
		index := runningStep(setup.steps, step)
		if index < 0 {
			return false
		}
		ended := &setup.steps[index]
		ended.State, ended.EndedAt, ended.BytesDone, ended.BytesTotal = manifest.StepDone, now, 0, 0
		if err != nil {
			ended.State, ended.Error = manifest.StepFailed, err.Error()
		}
		return true
	})
}

func (s runSteps) Cached(step string) {
	s.runs.changeSetup(s.runID, func(setup *runSetup, now string) bool {
		setup.steps = append(setup.steps, manifest.SetupStep{Step: step, State: manifest.StepCached, StartedAt: now, EndedAt: now})
		return true
	})
}

func (s runSteps) Progress(step string, done, total int64) {
	s.runs.changeSetup(s.runID, func(setup *runSetup, _ string) bool {
		index := runningStep(setup.steps, step)
		if index < 0 || total <= 0 {
			return false
		}
		setup.steps[index].BytesDone, setup.steps[index].BytesTotal = min(done, total), total
		now := s.runs.now()
		if done < total && now.Sub(setup.progressAt) < ProgressInterval {
			return false
		}
		setup.progressAt = now
		return true
	})
}

// runningStep is the index of step while it runs, -1 when it does not.
func runningStep(steps []manifest.SetupStep, step string) int {
	for index := len(steps) - 1; index >= 0; index-- {
		if steps[index].Step == step && steps[index].State == manifest.StepRunning {
			return index
		}
	}
	return -1
}

func (r *Runs) now() time.Time {
	if r.Now != nil {
		return r.Now()
	}
	return time.Now()
}

// changeSetup applies change to run runID's setup steps at now, and tells Changed when change says
// the host should report it now. A change it does not report now is carried by the next report.
func (r *Runs) changeSetup(runID string, change func(setup *runSetup, now string) bool) {
	r.startingMu.Lock()
	if r.setups == nil {
		r.setups = map[string]*runSetup{}
	}
	setup, ok := r.setups[runID]
	if !ok {
		setup = &runSetup{}
		r.setups[runID] = setup
	}
	tell := change(setup, r.now().UTC().Format(time.RFC3339Nano))
	setup.version++
	r.startingMu.Unlock()
	if tell && r.Changed != nil {
		r.Changed()
	}
}

// failSetup ends every step of run runID still running as failed with err, and answers the step the
// start failed in: the last that failed, "" when none did.
func (r *Runs) failSetup(runID string, err error) string {
	failed := ""
	r.changeSetup(runID, func(setup *runSetup, now string) bool {
		for index := range setup.steps {
			step := &setup.steps[index]
			if step.State == manifest.StepRunning {
				step.State, step.EndedAt, step.Error, step.BytesDone, step.BytesTotal = manifest.StepFailed, now, err.Error(), 0, 0
			}
			if step.State == manifest.StepFailed {
				failed = step.Step
			}
		}
		return false
	})
	return failed
}

// endSetup marks run runID's start ended: its steps are dropped once a report carried them
// (SetupStepsReported). A run whose start did not succeed is never reported again: its steps go now.
func (r *Runs) endSetup(runID string, started bool) {
	r.startingMu.Lock()
	defer r.startingMu.Unlock()
	if setup, ok := r.setups[runID]; ok {
		setup.ended = true
		if !started {
			delete(r.setups, runID)
		}
	}
}

// setupSteps are the setup steps of run runID as a report carries them, nil when it has none; the
// report is recorded as carrying this change of them.
func (r *Runs) setupSteps(runID string) []manifest.SetupStep {
	r.startingMu.Lock()
	defer r.startingMu.Unlock()
	setup, ok := r.setups[runID]
	if !ok || len(setup.steps) == 0 {
		return nil
	}
	setup.reported = setup.version
	return append([]manifest.SetupStep(nil), setup.steps...)
}

// SetupStepsReported is told a report reached Symphony: the steps of each run whose start ended,
// carried whole by it, are dropped.
func (r *Runs) SetupStepsReported() {
	r.startingMu.Lock()
	defer r.startingMu.Unlock()
	for runID, setup := range r.setups {
		if setup.ended && setup.reported == setup.version {
			delete(r.setups, runID)
		}
	}
}

var _ sandbox.SetupSteps = runSteps{}
