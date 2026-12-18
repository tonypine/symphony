package manifest

import "time"

// UndoReport is where a deploy's undo scripts stand (StepRunning, StepDone or StepFailed): why they failed, and the end
// of what they printed, no secret in either. The deploy serves all the same.
type UndoReport struct {
	State     string    `json:"state"`
	StartedAt time.Time `json:"started_at"`
	Seconds   int       `json:"seconds"`
	Error     string    `json:"error,omitempty"`
	Output    string    `json:"output,omitempty"`
}
