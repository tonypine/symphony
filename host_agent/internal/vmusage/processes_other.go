//go:build !darwin && !linux

package vmusage

import (
	"context"
	"log"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// readProcesses reads none: a Windows machine says its own figures only.
func readProcesses(context.Context, *log.Logger, WorkItemsOf, func(manifest.ProcessReading)) {}
