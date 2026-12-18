//go:build !windows

package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"log"
	"os"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/githubrunner"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/docker"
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

// agentStart records what the agent's start asks of its driver, in order.
type agentStart struct {
	asked    []string
	deadline bool
}

func (s *agentStart) CloseHomes(context.Context)        { s.asked = append(s.asked, "homes") }
func (s *agentStart) SweepAndroidMarks(context.Context) { s.asked = append(s.asked, "android") }
func (s *agentStart) DesktopUserName() string           { return "symphony-desktop" }
func (s *agentStart) EnsureDesktopUser(context.Context) (macuser.DesktopState, error) {
	s.asked = append(s.asked, "desktop user")
	return macuser.DesktopState{}, errors.New("dscl failed")
}
func (s *agentStart) SweepDesktop(ctx context.Context) {
	s.asked = append(s.asked, "desktop")
	_, s.deadline = ctx.Deadline()
}

// The agent's start ends what the agent before it left on the desktop, whatever else failed, and waits for
// a desktop another program holds no longer than its bound.
func TestTheAgentsStartClearsWhatTheAgentBeforeLeft(t *testing.T) {
	start := &agentStart{}
	clearWhatAgentsLeft(context.Background(), start, log.New(io.Discard, "", 0))
	if !slices.Equal(start.asked, []string{"homes", "android", "desktop user", "desktop"}) || !start.deadline {
		t.Fatalf("%+v", start)
	}
}

// startingJobs stands for a Mac's GitHub jobs at the agent's start.
type startingJobs struct {
	githubrunner.Machine
	fenced, served bool
	fails          error
}

func (j *startingJobs) FenceAtStart(context.Context) error { j.fenced = true; return j.fails }
func (j *startingJobs) ServeDesktops(context.Context)      { j.served = true }

// The agent's start loads the fence of the GitHub jobs' accounts, which pf forgot at the VM's start, and serves the desktops of
// the jobs that run; a fence that fails to load is logged with its cause, and the next job loads it again.
func TestTheAgentsStartFencesTheGitHubJobsAccountsAndServesTheirDesktops(t *testing.T) {
	jobs := &startingJobs{fails: errors.New("pfctl: no anchor")}
	before := macGitHubJobs
	t.Cleanup(func() { macGitHubJobs = before })
	macGitHubJobs = func(*macuser.Driver, *log.Logger) macGitHubJobsAtStart { return jobs }
	var logged bytes.Buffer
	if got := githubJobs(&macuser.Driver{}, log.New(&logged, "", 0)); got != githubrunner.Machine(jobs) || !jobs.fenced || !jobs.served {
		t.Fatalf("jobs %v, fenced %t, served %t", got, jobs.fenced, jobs.served)
	}
	if !strings.Contains(logged.String(), "pfctl: no anchor: the next GitHub job loads it again") {
		t.Fatalf("logged %q", logged.String())
	}
}

// The agent's start on Linux removes what a crash left of the GitHub jobs' disks; one that fails is logged with its cause.
func TestTheAgentsStartCleansTheGitHubJobsDisks(t *testing.T) {
	t.Setenv("PATH", t.TempDir())
	var logged bytes.Buffer
	if _, ok := githubJobs(&docker.Driver{}, log.New(&logged, "", 0)).(*githubrunner.Containers); !ok {
		t.Fatal("no containers")
	}
	if !strings.Contains(logged.String(), "what a crash left of the GitHub jobs' disks stays: ") || !strings.Contains(logged.String(), "docker") {
		t.Fatalf("logged %q", logged.String())
	}
}
