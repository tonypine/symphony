package main

import (
	"errors"
	"log"

	"github.com/tonypine/symphony/host_agent/internal/egress"
	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// execAsUser is the macOS helper; a Windows machine has none.
func execAsUser([]string) error { return errors.New("as-user runs on macOS only") }

// sandboxes is none: a Windows machine takes no run itself, its host VM does.
func sandboxes(*egress.Proxy, *log.Logger, sandboxOptions) (sandbox.Driver, *runnerrelease.Cache) {
	return nil, nil
}

// ensureDesktopUser is macOS's; a Windows machine has no desktop user.
func ensureDesktopUser([]string) error { return errors.New("desktop-user runs on macOS only") }
