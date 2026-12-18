//go:build !windows

package agent

import (
	"context"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/usage"
)

// usageDaemon is the socket of a Docker daemon on which site-2's web and a ticket's own web run, and counts what it is
// asked.
func usageDaemon(t *testing.T, asked *atomic.Int64) string {
	t.Helper()
	// A Unix socket's path is short: macOS's own temporary folders are too deep for one.
	folder, err := os.MkdirTemp("/tmp", "use")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(folder) })
	socket := filepath.Join(folder, "docker.sock")
	listener, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	server := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		asked.Add(1)
		answer := `{"HostConfig":{"Memory":536870912}}`
		switch {
		case r.URL.Path == "/containers/json":
			answer = `[{"Id":"c1","Labels":{"com.docker.compose.project":"site-2","com.docker.compose.service":"web"}},{"Id":"c2","Labels":{"com.docker.compose.project":"ticket","com.docker.compose.service":"web"}}]`
		case strings.HasSuffix(r.URL.Path, "/stats"):
			answer = `{"cpu_stats":{"cpu_usage":{"total_usage":1},"system_cpu_usage":9},"memory_stats":{"usage":55574528,"stats":{"inactive_file":0}}}`
		}
		_, _ = w.Write([]byte(answer))
	})}
	go func() { _ = server.Serve(listener) }()
	t.Cleanup(func() { _ = server.Close() })
	return socket
}

func TestAReportSaysWhatTheServicesOfStartedDeploysUse(t *testing.T) {
	fake := &symphony{manifest: site("hmf_1", "", "2")}
	a, _ := siteAgent(t, fake)
	var asked atomic.Int64
	a.Usage = usage.New(usageDaemon(t, &asked), a.Log)
	a.Pass(context.Background())
	if report := last(fake); report.Usage != nil {
		t.Fatalf("usage %+v before any reading", report.Usage)
	}
	ctx, cancel := context.WithCancel(context.Background())
	wait := a.readUsage(ctx)
	defer func() {
		cancel()
		wait()
	}()
	for deadline := time.Now().Add(5 * time.Second); last(fake).Usage == nil; time.Sleep(5 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("no report says what is used")
		}
		a.Pass(context.Background())
	}
	used := last(fake).Usage
	if len(used.Now) != 1 || used.Now["site-2/web"].MemoryMB != 53 || used.Now["site-2/web"].LimitMB != 512 || len(used.Buckets) != 1 {
		t.Fatalf("usage %+v", used)
	}
}

func TestAHostWithoutEnvironmentsReadsNoUsage(t *testing.T) {
	fake := &symphony{manifest: `{"id":"hmf_1","projects":[]}`}
	a, _ := setup(t, fake, &docker{})
	var asked atomic.Int64
	a.EnvironmentsOff, a.Usage = true, usage.New(usageDaemon(t, &asked), a.Log)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	a.readUsage(context.Background())()
	a.Pass(context.Background())
	if report := last(fake); report.Usage != nil || report.Stopping != nil || report.CarriesUndo || report.CarriesRemovals || asked.Load() != 0 {
		t.Fatalf("report %+v, asked %d", report, asked.Load())
	}
}
