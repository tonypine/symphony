package main

import (
	"bytes"
	"log"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/vmusage"
)

func TestOnlyALinuxHostWithALocalDaemonReadsUsage(t *testing.T) {
	var logs bytes.Buffer
	logger := log.New(&logs, "", 0)
	t.Setenv("DOCKER_HOST", "unix:///nonexistent/docker.sock")
	if usageMeter("linux", logger) == nil || usageMeter("darwin", logger) != nil || usageMeter("windows", logger) != nil || logs.Len() > 0 {
		t.Fatalf("logs %s", logs.String())
	}
	t.Setenv("DOCKER_HOST", "tcp://192.0.2.1:2375")
	if usageMeter("linux", logger) != nil || !strings.Contains(logs.String(), "is not a Unix socket") {
		t.Fatalf("logs %s", logs.String())
	}
}

func TestAVMPrintsItsDiagnosticsForTheMac(t *testing.T) {
	var out bytes.Buffer
	if err := printFromVM(vmusage.DiagnosticsCommand, &out, &out); err != nil || !strings.HasPrefix(out.String(), "[") {
		t.Fatalf("printed %.200s, %v", out.String(), err)
	}
}
