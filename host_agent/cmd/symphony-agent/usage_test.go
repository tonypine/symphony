package main

import (
	"bytes"
	"log"
	"os"
	"path/filepath"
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
	// A folder of the test's own: the machine's is its administrators' to read.
	folder, machines := t.TempDir(), vmusage.DiagnosticReports
	vmusage.DiagnosticReports = folder
	defer func() { vmusage.DiagnosticReports = machines }()
	if err := os.WriteFile(filepath.Join(folder, "mds_job.diag"), []byte("CPU limit"), 0o600); err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	if err := printFromVM(vmusage.DiagnosticsCommand, &out, &out); err != nil || !strings.Contains(out.String(), `"name":"mds_job.diag"`) {
		t.Fatalf("printed %.200s, %v", out.String(), err)
	}
}
