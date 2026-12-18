package apply

import (
	"context"
	"errors"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// Undo runs the undo of each of deploys that serves, once. The caller knows that nothing of the version it replaced is
// left, which the undone migrations would break. One that fails leaves the deploy as it is and is not run again: what it
// undid before it failed is not known.
func (d *Deployer) Undo(ctx context.Context, deploys []manifest.Deploy) {
	for _, deploy := range deploys {
		report := d.report(deploy.ID)
		ended := report.Undo != nil && report.Undo.State != manifest.StepRunning
		if deploy.Undo == "" || deploy.State == manifest.DeployRunning || report.State != manifest.DeployStarted || ended {
			continue
		}
		d.undo(ctx, deploy)
	}
}

func (d *Deployer) undo(ctx context.Context, deploy manifest.Deploy) {
	if d.report(deploy.ID).Undo == nil {
		// What the disk does not take is kept in memory, and the container says whether it ran.
		_ = d.change(deploy.ID, func(report *manifest.DeployReport) {
			report.Undo = &manifest.UndoReport{State: manifest.StepRunning, StartedAt: time.Now().UTC()}
		})
	}
	printed, err := d.runUndo(ctx, deploy)
	if err != nil && (ctx.Err() != nil || errors.Is(err, errOutOfSight) || d.unanswered(ctx, err)) {
		d.Log.Printf("the undo of deploy %s waits: %v", deploy.ID, err)
		return
	}
	redact := d.redactor(deploy.Project)
	_ = d.change(deploy.ID, func(report *manifest.DeployReport) {
		undo := *report.Undo
		undo.State, undo.Output = manifest.StepDone, redact(printed)
		undo.Seconds = int(time.Since(undo.StartedAt).Seconds())
		if err != nil {
			reason := &failure{reason: err.Error()}
			errors.As(err, &reason)
			undo.State, undo.Error, undo.Output = manifest.StepFailed, redact(reason.reason), redact(reason.output)
		}
		report.Undo = &undo
	})
	if err != nil {
		d.Log.Printf("the undo of deploy %s failed", deploy.ID)
	}
}

func (d *Deployer) runUndo(ctx context.Context, deploy manifest.Deploy) (string, error) {
	if err := d.pullMissing(ctx, deploy); err != nil {
		return "", err
	}
	if deploy.Data != "" {
		if err := d.healthy(ctx, deploy.Data, d.DataWithin); err != nil {
			return "", err
		}
	}
	return d.runOnce(ctx, deploy, deploy.Undo, "undo")
}
