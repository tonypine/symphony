//go:build !windows

package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"testing"
	"time"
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
