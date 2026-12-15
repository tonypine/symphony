//go:build !windows

package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"log"
	"os"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/sandbox/macuser"
)

// The enrolment script's output carries the failed step: its error is the last thing on stderr.
func TestAFailedDesktopProvisioningPrintsItsErrorAfterItsProgress(t *testing.T) {
	var progress, failures bytes.Buffer
	err := runProvisioning(time.Minute, func(ctx context.Context, out io.Writer) error {
		if _, hasDeadline := ctx.Deadline(); !hasDeadline {
			t.Error("no deadline")
		}
		_, _ = io.WriteString(out, "installed: developer mode\n")
		return errors.New("provisioning the desktop: Node 22: /opt/homebrew/bin/mise install node@22 exited with status 1; stderr: offline")
	}, &progress, &failures)
	if err == nil || progress.String() != "installed: developer mode\n" ||
		failures.String() != "error: provisioning the desktop: Node 22: /opt/homebrew/bin/mise install node@22 exited with status 1; stderr: offline\n" {
		t.Fatalf("%v %q %q", err, progress.String(), failures.String())
	}
	failures.Reset()
	if err := runProvisioning(time.Minute, func(context.Context, io.Writer) error { return nil }, &progress, &failures); err != nil || failures.Len() != 0 {
		t.Fatalf("%v %q", err, failures.String())
	}
}

// The desktop user's settings are applied by the agent's own program, run again as that user: a driver
// that does not know its path sets none of them (Setup Assistant then opens at the first login).
func TestTheDesktopUsersDriverRunsThisProgram(t *testing.T) {
	own, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	driver, err := desktopUserDriver(log.New(io.Discard, "", 0), "")
	if err != nil || len(driver.AsUser) == 0 || driver.AsUser[0] != own {
		t.Fatalf("as-user = %v, %v", driver.AsUser, err)
	}
	if driver, _ = desktopUserDriver(log.New(io.Discard, "", 0), "runner"); driver.DesktopUserName() != "runner" {
		t.Fatalf("the desktop user is %s", driver.DesktopUserName())
	}
}

// A desktop setting that could not be set fails the provisioning; the agent's start only logs it.
func TestADesktopSettingThatCannotBeSetFailsTheProvisioning(t *testing.T) {
	unset := errors.New("!! defaults write: exit 1")
	ensure := func(context.Context) (macuser.DesktopState, error) { return macuser.DesktopState{Unset: unset}, nil }
	if err := provisionDesktopUser(log.New(io.Discard, "", 0), "symphony-desktop", ensure); !errors.Is(err, unset) {
		t.Fatalf("provisioning = %v", err)
	}
	if _, err := logDesktopUser(log.New(io.Discard, "", 0), "symphony-desktop", ensure); err != nil {
		t.Fatalf("the agent's start = %v", err)
	}
}
