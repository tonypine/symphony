package main

import (
	"context"
	"errors"
	"log"
	"path/filepath"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/egress"
	"github.com/tonypine/symphony/host_agent/internal/jobvm"
	"github.com/tonypine/symphony/host_agent/internal/machine"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/ticketvm"
)

// ticketVMProxyPort is the port of the Mac the tickets' VMs leave through.
const ticketVMProxyPort = 43128

// ticketVMs are a Mac's tickets' VMs, made from the job copy of jobs and started in the places they share with its job VMs.
// releases is the cache the runs' runners come from; said is what Symphony says a ticket's VM is made with
// (Agent.TicketVMSettings), and changed is told that one was made, started, stopped or went.
func ticketVMs(jobs *jobvm.Machine, said func() *channel.TicketVMSettings, changed func(), proxy *egress.Proxy, releases, agent, roots string, logger *log.Logger) *ticketvm.Driver {
	return &ticketvm.Driver{
		Tart: jobs.Tart, Launchctl: jobs.Launchctl, Dir: filepath.Join(jobs.Dir, "ticket-vms"), UID: jobs.UID, Path: jobs.Path, Run: jobs.Run,
		Proxy: proxy, ProxyPort: ticketVMProxyPort, Gateway: ticketvm.MacGateway,
		Copy: jobs.UseCopy, Offered: jobs.Offered,
		PlacesHere: func(ctx context.Context) (int, error) { return jobs.TicketPlaces(ctx, ticketvm.NamePrefix) },
		Place: func(ctx context.Context, vm string) (func(), error) {
			started, err := jobs.TakeTicketPlace(ctx, vm)
			if jobvm.IsFull(err) {
				return nil, &commands.Declined{Code: commands.DeclinedFull, Reason: err.Error()}
			}
			return started, err
		},
		Size: func() ticketvm.Size {
			if settings := said(); settings != nil {
				return ticketvm.Size{CPUs: settings.CPU, MemoryMB: settings.MemoryMB}
			}
			return ticketVMSize(jobs.MacCores(), jobs.MacMemoryMB())
		},
		Changed:     changed,
		Usage:       jobs.Usage,
		FreeDiskGB:  freeDiskGB,
		DiskFloorGB: 20,
		Releases:    releases, AgentProgram: agent, CABundle: roots,
		StartWithin: 3 * time.Minute, StopWithin: time.Minute, UnusedFor: 5 * time.Minute, Poll: time.Second,
		Log: logger,
	}
}

// ticketVMSize is what a ticket's VM is made with when Symphony says nothing of it, as one from before the setting: of a Mac
// of cores and memoryMB, two run at once, 6 cores and 8 GB each where the Mac
// has them beside 8 GB of its own.
func ticketVMSize(cores, memoryMB int) ticketvm.Size {
	return ticketvm.Size{CPUs: max(2, min(6, cores/2)), MemoryMB: max(4096, min(8192, (memoryMB-8192)/2))}
}

func freeDiskGB() (float64, error) {
	if free := machine.DiskFreeGB(); free > 0 {
		return free, nil
	}
	return 0, errors.New("the system does not say")
}
