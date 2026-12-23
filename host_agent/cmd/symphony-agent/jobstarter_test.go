//go:build !windows

package main

import (
	"bytes"
	"log"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/jobvm"
)

func TestTheJobStarterRunsTheJobAsItsChildAndEndsAsItDid(t *testing.T) {
	var failures bytes.Buffer
	for _, job := range []struct {
		command []string
		status  int
	}{
		{[]string{"/bin/sh", "-c", "exit 0"}, 0},
		{[]string{"/bin/sh", "-c", "exit 3"}, 3},
		{[]string{"/bin/sh", "-c", "kill -TERM $$"}, 128 + 15},
		{[]string{"/nonexistent/program"}, 127},
		{nil, 2},
	} {
		if got := startJob(job.command, &failures); got != job.status {
			t.Fatalf("%q ended %d, not %d", job.command, got, job.status)
		}
	}
	if !strings.Contains(failures.String(), "/nonexistent/program could not start") || !strings.Contains(failures.String(), "no program to start") {
		t.Fatalf("said %q", failures.String())
	}
}

// Only a Mac's machine runs job VMs, sized as Symphony last said, with the defaults for what it left out.
func TestAMacsMachineRunsJobVMsSizedAsSymphonySaid(t *testing.T) {
	if machineJobVMs("windows", "", "", "") != nil || machineJobVMs("linux", "", "", "") != nil {
		t.Fatal("only a Mac's machine runs job VMs")
	}
	said := &channel.JobVMSettings{CPU: 4, MemoryMB: 8192, Slots: 2}
	jobs, ok := machineJobVMs("darwin", t.TempDir(), "/opt/homebrew/bin/tart", "image")(func() *channel.JobVMSettings { return said }, log.New(&bytes.Buffer{}, "", 0)).(*jobvm.Machine)
	if !ok {
		t.Fatal("not the job VMs")
	}
	if got := jobs.Settings(); got != (jobvm.Settings{CPUs: 4, MemoryMB: 8192, Slots: 2}) {
		t.Fatalf("settings %+v", got)
	}
	if got := jobVMSettings(nil); got != jobvm.DefaultSettings {
		t.Fatalf("settings %+v", got)
	}
}
