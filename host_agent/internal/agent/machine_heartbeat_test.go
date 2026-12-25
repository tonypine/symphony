package agent

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/hyperv"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

func (s *symphony) taken() []manifest.Report {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]manifest.Report(nil), s.reports...)
}

// runUntilEnd runs the agent and answers what ends it and waits for its end.
func runUntilEnd(t *testing.T, a *Agent) (end func()) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- a.Run(ctx) }()
	// A test that fails first ends it too: the fake Symphony closes only once no request is open.
	t.Cleanup(cancel)
	return func() {
		t.Helper()
		cancel()
		select {
		case err := <-done:
			if err != nil {
				t.Fatal(err)
			}
		case <-time.After(5 * time.Second):
			t.Fatal("the agent did not end")
		}
	}
}

// A connection that keeps the command stream's keep-alives coming and answers no new request: what kept a machine silent
// for two hours, until Symphony restarted. The machine reports again over another connection, and says what it missed.
func TestAMachineReportsAgainOnceItsConnectionAnswersNoMoreRequests(t *testing.T) {
	fake := &symphony{}
	var stuck atomic.Value
	stuck.Store("")
	var reportedOver atomic.Value
	reportedOver.Store("")
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/agent/commands" {
			for r.Context().Err() == nil {
				_, _ = fmt.Fprint(w, ": ping\n\n")
				w.(http.Flusher).Flush()
				time.Sleep(10 * time.Millisecond)
			}
			return
		}
		if stuck.Load() == r.RemoteAddr {
			<-r.Context().Done()
			return
		}
		if r.URL.Path == "/agent/report" {
			reportedOver.Store(r.RemoteAddr)
		}
		fake.ServeHTTP(w, r)
	}))
	server.EnableHTTP2 = true
	server.StartTLS()
	t.Cleanup(server.Close)
	// Symphony's certificate is a public one, as on the machine that fell silent: the agent uses Go's default transport.
	usual := http.DefaultTransport
	http.DefaultTransport = server.Client().Transport
	t.Cleanup(func() { http.DefaultTransport = usual })

	a := machineAgent(t, fake, &fakeVM{exists: true, owner: madeForThisMachine, state: "Running"})
	if err := os.WriteFile(filepath.Join(a.ConfigDir, "url"), []byte(server.URL+"/agent\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	a.requestTimeout = 150 * time.Millisecond
	end := runUntilEnd(t, a)
	eventually(t, "a first report", func() bool { return len(fake.taken()) > 0 })

	stuck.Store(reportedOver.Load())
	before := len(fake.taken())
	eventually(t, "a report of the missed ones", func() bool {
		for _, report := range fake.taken()[before:] {
			if missed := report.MissedReports; missed != nil {
				// Go words the deadline one way or the other, by what notices it first.
				timedOut := strings.Contains(missed.Error, "Client.Timeout exceeded") || strings.Contains(missed.Error, "context deadline exceeded")
				if missed.Count < 1 || missed.Since == "" || !strings.Contains(missed.Error, "/agent/report") || !timedOut {
					t.Fatalf("missed = %+v", missed)
				}
				return true
			}
		}
		return false
	})
	count := len(fake.taken())
	eventually(t, "the reports after it", func() bool { return len(fake.taken()) > count+1 })
	if reports := fake.taken(); reports[len(reports)-1].MissedReports != nil {
		t.Fatalf("told again = %+v", reports[len(reports)-1].MissedReports)
	}
	end()
}

// silentVM is a VM whose hypervisor answers nothing while silent is set.
type silentVM struct {
	*fakeVM
	silent atomic.Bool
}

func (v *silentVM) Inspect(ctx context.Context) (hyperv.State, error) {
	if v.silent.Load() {
		<-ctx.Done()
		return hyperv.State{}, ctx.Err()
	}
	return v.fakeVM.Inspect(ctx)
}

func TestAMachineReportsWhileItsHypervisorDoesNotAnswerAndSaysWhatItWaitsOn(t *testing.T) {
	fake := &symphony{}
	vm := &silentVM{fakeVM: &fakeVM{exists: true, owner: madeForThisMachine, state: "Running"}}
	a := machineAgent(t, fake, vm)
	a.AnswerTimeout = 500 * time.Millisecond
	end := runUntilEnd(t, a)
	eventually(t, "the VM reported", func() bool {
		reports := fake.taken()
		return len(reports) > 0 && reports[len(reports)-1].HostVM.State == "Running"
	})
	before := len(fake.taken())
	vm.silent.Store(true)
	said := func(what, state string) func() bool {
		return func() bool {
			for _, report := range fake.taken()[before:] {
				if strings.Contains(report.Error, what) && report.HostVM.State == state && report.HostVMs != nil && report.Runs == nil {
					return true
				}
			}
			return false
		}
	}
	eventually(t, "a report beside the pass that waits", said("for the state of the host VM symphony-host", "Running"))
	eventually(t, "a pass that went on without the answer", said("the hypervisor gave no answer in 500ms", "Unknown"))
	vm.silent.Store(false)
	eventually(t, "the VM seen again", func() bool {
		reports := fake.taken()
		last := reports[len(reports)-1]
		return last.Error == "" && last.HostVM.State == "Running"
	})
	end()
}

func TestAMachinesHeartbeatIsSentOnlyWhenNoReportWas(t *testing.T) {
	fake := &symphony{}
	a := machineAgent(t, fake, &fakeVM{exists: true, owner: madeForThisMachine, state: "Running"})
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	a.firstVM().recordOutcome("vm.restart", "vms_1", nil)
	a.MachinePass(context.Background())
	// What Symphony finds a ticket's sandbox by: a report without it would say the sandbox is gone.
	a.heartbeat.last.Capacity = &manifest.Capacity{HostKind: "macos", Sandboxes: []string{"web-issue-1"}}
	a.MachineHeartbeat(context.Background(), time.Now())
	if reports := fake.taken(); len(reports) != 1 || reports[0].HostVM.LastCommand == nil {
		t.Fatalf("reports = %+v", reports)
	}
	a.MachineHeartbeat(context.Background(), time.Now().Add(silentPasses*a.Interval))
	reports := fake.taken()
	if len(reports) != 2 || reports[1].HostVM.State != "Running" || reports[1].HostVM.LastCommand != nil || reports[1].Error != "" {
		t.Fatalf("reports = %+v", reports)
	}
	if reports[1].Runs != nil || reports[1].Capacity == nil || len(reports[1].Capacity.Sandboxes) != 1 {
		t.Fatalf("report = %+v", reports[1])
	}
}
