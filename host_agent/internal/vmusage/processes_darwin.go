package vmusage

import (
	"context"
	"io"
	"log"
	"os"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/desktop"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// readProcesses calls taken with a reading of the processes each processInterval, until ctx ends: from one top that stays
// running and, where the agent is root, one powermetrics.
func readProcesses(ctx context.Context, logger *log.Logger, _ WorkItemsOf, taken func(manifest.ProcessReading)) {
	processes := &macProcesses{agent: os.Getpid(), pathOf: desktop.ExecutablePath}
	var programs sync.WaitGroup
	defer programs.Wait()
	if os.Geteuid() == 0 {
		programs.Add(1)
		go func() {
			defer programs.Done()
			// Why a sample did not read is logged once: top's figures stand for it, with no process that ended among them.
			var unread sync.Once
			keepRunning(ctx, logger, "powermetrics", startAgainAfter, func() error {
				return Run(ctx, func(output io.Reader) error {
					return readPowermetrics(output, func(coalitions []coalition) { processes.keepCoalitions(coalitions, time.Now()) }, func(err error) {
						unread.Do(func() { logger.Printf("vm usage: a sample of powermetrics did not read: %v", err) })
					})
				}, "/usr/bin/powermetrics", powermetricsArguments...)
			})
		}()
	}
	keepRunning(ctx, logger, "top", startAgainAfter, func() error {
		return Run(ctx, func(output io.Reader) error {
			return readTop(output, func(sample []process) { taken(processes.reading(sample, time.Now())) })
		}, "/usr/bin/top", topArguments...)
	})
}
