package main

import (
	"context"
	"errors"
	"io"
	"log"

	"github.com/tonypine/symphony/host_agent/internal/egress"
	"github.com/tonypine/symphony/host_agent/internal/githubrunner"
	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/vmcheck"
)

// execAsUser is the macOS helper; a Windows machine has none.
func execAsUser([]string) error { return errors.New("as-user runs on macOS only") }

// sandboxes is none: a Windows machine takes no run itself, its host VM does.
func sandboxes(*egress.Proxy, *log.Logger, sandboxOptions) (sandbox.Driver, *runnerrelease.Cache) {
	return nil, nil
}

// ensureDesktopUser is macOS's; a Windows machine has no desktop user.
func ensureDesktopUser([]string) error { return errors.New("desktop-user runs on macOS only") }

// provisionDesktop is macOS's; a Windows machine has no desktop to provision.
func provisionDesktop([]string, io.Writer, io.Writer) error {
	return errors.New("provision-desktop runs on macOS only")
}

// provisionOperator is macOS's; a Windows machine has no SSH access of Symphony's.
func provisionOperator([]string, io.Writer, io.Writer) error {
	return errors.New("provision-operator runs on macOS only")
}

// setUpPlatform is a host VM's; a Windows machine is none.
func setUpPlatform(context.Context, string, bool, io.Writer) error {
	return errors.New("set-up runs in a host VM only")
}

// vmChecks is a host VM's; a Windows machine is none.
func vmChecks(sandbox.Driver, string) []vmcheck.Check { return nil }

// githubJobs is a host VM's; a Windows machine is none.
func githubJobs(sandbox.Driver, *log.Logger) githubrunner.Machine { return nil }

// screenshot is macOS's; a Windows machine's desktop is a person's.
func screenshot(io.Writer, io.Writer) error { return errors.New("screenshot runs on macOS only") }
