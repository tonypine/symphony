// Package hostagent holds the source of what a new host VM is set up with: its text names the set-up's version
// (hostvm.SetUpVersion), so that a change of the set-up is a new version without anybody saying so.
package hostagent

import "embed"

// MacSetUp is what `symphony-agent set-up` runs on a Mac VM, and LinuxSetUp on a Linux one.
// TestTheSetUpsSourcesHoldAllItRuns (macuser) fails when one that it runs is not here.
var (
	//go:embed internal/sandbox/macuser/vmsetup.go internal/sandbox/macuser/desktopprovisioning.go internal/sandbox/macuser/desktopuser.go
	//go:embed internal/sandbox/macuser/desktopready.go internal/sandbox/macuser/desktop-root.sh internal/sandbox/macuser/desktop-user.sh
	//go:embed internal/sandbox/macuser/input.swift
	MacSetUp embed.FS
	//go:embed internal/linuxsetup/linuxsetup.go
	LinuxSetUp embed.FS
)
