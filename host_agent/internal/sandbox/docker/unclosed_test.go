package docker

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// A runner that dies, or is killed, in the middle of a pass asks nothing: the host notices it is gone, ends
// the app through the adapter's bin/end-app and says what is so, until the app is gone. While the runner
// answers, the pass is its own to end.
func TestAPassWhoseRunnerCrashedIsEndedCheckedAndToldByALinuxHost(t *testing.T) {
	asked, again := runnerAskedEvery, unclosedAgainEvery
	runnerAskedEvery, unclosedAgainEvery = 20*time.Millisecond, 20*time.Millisecond
	t.Cleanup(func() { runnerAskedEvery, unclosedAgainEvery = asked, again })
	f := setup(t)
	folder := artifact(t, true)
	if err := os.WriteFile(filepath.Join(folder, "bin", "end-app"), []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("FAKE_ADAPTER", folder)
	says := func(answer string) {
		// Whole or not at all: it is read while it is written.
		if err := os.WriteFile(filepath.Join(f.state, "end-app.new"), []byte(answer), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.Rename(filepath.Join(f.state, "end-app.new"), filepath.Join(f.state, "end-app")); err != nil {
			t.Fatal(err)
		}
	}
	says(`{"closed":false,"detail":"com.example is still running (pid 7)"}`)
	box, err := f.driver.Create(context.Background(), parsedSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = f.driver.Remove(context.Background(), box) })
	told := make(chan struct{}, 100)
	f.driver.passesChanged = func() { told <- struct{}{} }

	// The runner's process is there, frozen: nothing answers on its control socket. Nor is a container that
	// cannot be asked a proof that it is gone.
	runner := filepath.Join(f.state, "runner")
	if err := os.WriteFile(runner, []byte("40 /opt/symphony/runners/x/bin/beam.smp -extra start --spec /tmp/s --control /run/symphony/control.sock\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	connection, _ := openSession(t, filepath.Join(f.control, box.Key, "agent.sock"),
		`{"adapter":"android-appium","tree":"`+adapterTree+`","target":{"app_package":"com.example"},"pass_id":"run-1"}`)
	time.Sleep(10 * runnerAskedEvery)
	if passes := f.driver.UnclosedPasses(); len(passes) != 0 || len(f.linesStarting(t, "exec -u runner symphony-sbx-formbricks-SY-1 sh -c ")) != 0 {
		t.Fatalf("a live runner's pass was ended: %+v", passes)
	}

	topFails := filepath.Join(f.state, "top-fails")
	if err := os.WriteFile(topFails, nil, 0o644); err != nil {
		t.Fatal(err)
	}
	// It dies, and its side of the session with it.
	if err := os.Remove(runner); err != nil {
		t.Fatal(err)
	}
	connection.Close()
	time.Sleep(10 * runnerAskedEvery)
	if passes := f.driver.UnclosedPasses(); len(passes) != 0 {
		t.Fatalf("told gone by a container that did not answer: %+v", passes)
	}
	if err := os.Remove(topFails); err != nil {
		t.Fatal(err)
	}
	await := func(state, detail string) {
		t.Helper()
		select {
		case <-told:
		case <-time.After(10 * time.Second):
			t.Fatalf("not told it is %s", state)
		}
		passes := f.driver.UnclosedPasses()
		if len(passes) != 1 || passes[0].PassID != "run-1" || passes[0].State != state || passes[0].HoldsDesktop || !strings.Contains(passes[0].Detail, detail) {
			t.Fatalf("%+v", passes)
		}
		f.driver.UnclosedPassesReported()
	}
	await(manifest.PassStillRunning, "com.example is still running (pid 7)")
	says(`{"closed":true}`)
	await(manifest.PassGone, "")
	if passes := f.driver.UnclosedPasses(); len(passes) != 0 {
		t.Fatalf("said again: %+v", passes)
	}
}
