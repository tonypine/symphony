package apply

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

const startsUndo = "compose -p shop-production-abc up -d --no-deps --no-recreate --pull never undo-abc"

// pass is what the agent does of a deploy at each pass.
func pass(t *testing.T, d *Deployer, deploy manifest.Deploy) manifest.DeployReport {
	t.Helper()
	if err := d.Converge(context.Background(), []manifest.Deploy{deploy}, false, nil); err != nil {
		t.Fatal(err)
	}
	d.Undo(context.Background(), []manifest.Deploy{deploy})
	return d.Reported()[0]
}

func TestAnUndoRunsOnceWhateverTheAgentForgets(t *testing.T) {
	docker := &dockerDouble{exit: map[string]string{"undo-abc": "0"}, prints: map[string]string{"undo-abc": "0004_a.sql undone with hunter2"}}
	root, dir := t.TempDir(), t.TempDir()
	first := docker.deployer(t, root, dir)
	for range 2 {
		report := pass(t, first, rolledBack)
		if report.State != manifest.DeployStarted || report.Undo == nil || report.Undo.State != manifest.StepDone || report.Undo.StartedAt.IsZero() || report.Undo.Output != "0004_a.sql undone with …" {
			t.Fatalf("%+v, undo %+v", report, report.Undo)
		}
	}
	// An agent that starts again goes by its disk, and one whose disk lost it by the container.
	for what, d := range map[string]*Deployer{"restarted": docker.deployer(t, root, dir), "forgetful": docker.deployer(t, root, t.TempDir())} {
		if report := pass(t, d, rolledBack); report.Undo == nil || report.Undo.State != manifest.StepDone || report.Undo.Output == "" {
			t.Fatalf("%s: %+v", what, report.Undo)
		}
	}
	if docker.ran(startsUndo) != 1 {
		t.Fatalf("changes:\n%s", strings.Join(docker.changes, "\n"))
	}
	// Every other time it was brought up, without the profile the undo is in.
	if docker.ran("compose -p shop-production-abc up -d --pull never") != 4 || docker.ran("compose") != 5 {
		t.Fatalf("changes:\n%s", strings.Join(docker.changes, "\n"))
	}
	// Taking the project down reaches every profile.
	if err := docker.applier(root).Apply(context.Background(), manifest.Manifest{}, false); err != nil || docker.ran("compose -p shop-production-abc --profile * down") != 1 {
		t.Fatalf("%v", err)
	}
}

func TestAnUndoThatFailsLeavesTheDeployServingAndIsNotRunAgain(t *testing.T) {
	docker := &dockerDouble{exit: map[string]string{"undo-abc": "3"}, prints: map[string]string{"undo-abc": "refused for hunter2"}}
	root, dir := t.TempDir(), t.TempDir()
	for range 2 {
		report := pass(t, docker.deployer(t, root, dir), rolledBack)
		if report.State != manifest.DeployStarted || report.Error != "" || report.Undo.State != manifest.StepFailed || report.Undo.Error != "The undo ended with status 3." || report.Undo.Output != "refused for …" {
			t.Fatalf("%+v, undo %+v", report, report.Undo)
		}
	}
	if docker.ran(startsUndo) != 1 || docker.ran("compose -p shop-production-abc --profile") != 0 {
		t.Fatalf("changes:\n%s", strings.Join(docker.changes, "\n"))
	}
}

func TestAnUndoThatDoesNotEndIsStopped(t *testing.T) {
	docker := &dockerDouble{fails: map[string]string{"wait": "never ends"}, prints: map[string]string{"undo-abc": "going"}}
	d := docker.deployer(t, t.TempDir(), t.TempDir())
	d.MigrateWithin = 10 * time.Millisecond
	if report := pass(t, d, rolledBack); report.Undo.Error != "The undo did not end within 10ms, and was stopped." || report.Undo.Output != "going" || docker.ran("stop -t 10 undo-abc-1") != 1 {
		t.Fatalf("%+v\n%s", report.Undo, strings.Join(docker.changes, "\n"))
	}
}

// Docker or Symphony away, or an undo whose end could not be read: it is waited for at the next pass, not run again.
func TestAnUndoWaitsForWhatDoesNotAnswer(t *testing.T) {
	docker := &dockerDouble{exit: map[string]string{"undo-abc": "0"}, fails: map[string]string{"image inspect": "no such image"}}
	d := docker.deployer(t, t.TempDir(), t.TempDir())
	away, pull := errors.New("Symphony does not answer"), d.Pull
	d.Retry = func(err error) bool { return errors.Is(err, away) }
	d.Pull = func(context.Context, string, string) error { return away }
	if report := pass(t, d, rolledBack); report.Undo.State != manifest.StepRunning || docker.ran(startsUndo) != 0 {
		t.Fatalf("undo %+v", report.Undo)
	}
	d.Pull = pull
	docker.fails["wait"] = "unexpected EOF"
	if report := pass(t, d, rolledBack); report.Undo.State != manifest.StepRunning || docker.ran("pull ghcr.io/example/shop@sha256:1") != 1 {
		t.Fatalf("undo %+v", report.Undo)
	}
	delete(docker.fails, "wait")
	if report := pass(t, d, rolledBack); report.Undo.State != manifest.StepDone || docker.ran(startsUndo) != 1 {
		t.Fatalf("undo %+v\n%s", report.Undo, strings.Join(docker.changes, "\n"))
	}

	// Data that does not become healthy fails it before anything ran.
	dataless := rolledBack
	dataless.ID, dataless.Data, d.DataWithin = "dep_2", "shop-production", time.Nanosecond
	if report := pass(t, d, dataless); report.Undo.State != manifest.StepFailed || report.Undo.Error != "shop-production has no containers" {
		t.Fatalf("undo %+v", report.Undo)
	}
}

func TestOnlyADeployThatServesIsUndone(t *testing.T) {
	docker := &dockerDouble{exit: map[string]string{}}
	d := docker.deployer(t, t.TempDir(), t.TempDir())
	running := rolledBack
	running.State, running.Project.Services = manifest.DeployRunning, nil
	if report := pass(t, d, running); report.State != manifest.DeployStarted || report.Undo != nil {
		t.Fatalf("%+v", report)
	}
	none := rolledBack
	none.Undo = ""
	if report := pass(t, d, none); report.Undo != nil || docker.ran(startsUndo) != 0 {
		t.Fatalf("%+v", report)
	}
}
