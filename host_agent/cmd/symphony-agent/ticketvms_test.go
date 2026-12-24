package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"log"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/egress"
	"github.com/tonypine/symphony/host_agent/internal/jobvm"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/ticketvm"
)

// macWithTwoVMs is a Mac whose tart runs two macOS VMs.
type macWithTwoVMs struct{}

func (macWithTwoVMs) Run(_ context.Context, _ io.Reader, _ string, args ...string) (string, error) {
	switch args[0] {
	case "list":
		return `[{"Name":"one","State":"running"},{"Name":"two","State":"running"}]`, nil
	case "get":
		return `{"OS":"darwin"}`, nil
	}
	return "", errors.New(args[0] + " was not to run")
}

// A run that comes while the Mac runs its two macOS VMs is placed again, not failed.
func TestARunOnAMacWithNoPlaceLeftIsDeclinedAsFull(t *testing.T) {
	logger := log.New(&bytes.Buffer{}, "", 0)
	proxy := egress.New(logger)
	defer proxy.Close()
	jobs := jobvm.New(t.TempDir(), "tart", "image", logger)
	jobs.Run = macWithTwoVMs{}
	driver := ticketVMs(jobs, nil, nil, proxy, t.TempDir(), "agent", "", logger)
	_, err := driver.Place(context.Background(), ticketvm.NamePrefix+"greet-1")
	var declined *commands.Declined
	if !errors.As(err, &declined) || declined.Code != commands.DeclinedFull || !strings.Contains(declined.Reason, "two macOS VMs") {
		t.Fatalf("%v", err)
	}
	if places, err := driver.PlacesHere(context.Background()); err != nil || places != 0 {
		t.Fatalf("%d places, %v", places, err)
	}
}

// A ticket's VM is made with what Symphony says, and with what the Mac can give under a Symphony that says nothing of it.
func TestATicketsVMIsMadeWithWhatSymphonySays(t *testing.T) {
	jobs := jobvm.New(t.TempDir(), "tart", "image", log.New(&bytes.Buffer{}, "", 0))
	jobs.MacCores, jobs.MacMemoryMB = func() int { return 12 }, func() int { return 32768 }
	var said *channel.TicketVMSettings
	driver := ticketVMs(jobs, func() *channel.TicketVMSettings { return said }, nil, nil, "", "agent", "", nil)
	if got := driver.Size(); got != (ticketvm.Size{CPUs: 6, MemoryMB: 8192}) {
		t.Fatalf("said nothing: %+v", got)
	}
	said = &channel.TicketVMSettings{CPU: 3, MemoryMB: 6144}
	if got := driver.Size(); got != (ticketvm.Size{CPUs: 3, MemoryMB: 6144}) {
		t.Fatalf("said %+v: %+v", said, got)
	}
}

func TestATicketsVMIsHalfOfWhatTheMacCanGive(t *testing.T) {
	for _, c := range []struct {
		cores, memoryMB int
		want            ticketvm.Size
	}{{12, 32768, ticketvm.Size{CPUs: 6, MemoryMB: 8192}}, {8, 16384, ticketvm.Size{CPUs: 4, MemoryMB: 4096}}, {24, 131072, ticketvm.Size{CPUs: 6, MemoryMB: 8192}}} {
		if got := ticketVMSize(c.cores, c.memoryMB); got != c.want {
			t.Errorf("%d cores, %d MB: %+v", c.cores, c.memoryMB, got)
		}
	}
}
