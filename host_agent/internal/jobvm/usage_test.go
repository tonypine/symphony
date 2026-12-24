package jobvm

import (
	"context"
	"io"
	"log"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/vmusage"
)

// readers has m read what its job VMs use by readers that say one line each, and answers how each was started.
func readers(m *Machine) (started func() []string) {
	m.Usage = vmusage.NewFollower(&vmusage.Recorder{}, log.New(io.Discard, "", 0))
	var mu sync.Mutex
	var commands []string
	m.Usage.Stream = func(ctx context.Context, read func(io.Reader) error, _ string, arguments ...string) error {
		mu.Lock()
		commands = append(commands, strings.Join(arguments, " "))
		mu.Unlock()
		_ = read(strings.NewReader(`{"cores":4,"memory_mb":6144,"whole":{"cpu_cores":1}}` + "\n"))
		<-ctx.Done()
		return ctx.Err()
	}
	return func() []string {
		mu.Lock()
		defer mu.Unlock()
		return append([]string{}, commands...)
	}
}

// A job VM is read from when it is ready until it goes, by an agent that starts meanwhile too, and what macOS wrote in it
// is asked for before it is deleted.
func TestAJobVMIsReadWhileItIsThereAndItsDiagnosticsKeptBeforeItGoes(t *testing.T) {
	w := newWorld(t)
	first, _ := w.machine(oneSlot)
	firstStarted := readers(first)
	keep(first, newClock(first), "greet")
	if err := first.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	want := "exec " + NamePrefix + "greet /usr/bin/sudo -n " + agentProgram + " read-usage"
	waitUntil(t, func() bool { return len(firstStarted()) == 1 })
	if got := firstStarted(); got[0] != want {
		t.Fatalf("read by %q", got)
	}

	second, _ := w.machine(oneSlot)
	second.Dir, second.AgentProgram = first.Dir, first.AgentProgram
	secondStarted := readers(second)
	second.Recover(context.Background())
	waitUntil(t, func() bool { return len(secondStarted()) == 1 })
	if err := second.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if w.vm(NamePrefix+"greet") != nil {
		t.Fatal("the job VM is still there")
	}
	seen := w.seen()
	if asked, deleted := strings.Index(seen, vmusage.DiagnosticsCommand), strings.Index(seen, "tart delete "+NamePrefix+"greet"); asked < 0 || deleted < asked {
		t.Fatalf("the diagnostics were not asked for before the deletion:\n%s", seen)
	}
	var report manifest.Report
	second.Usage.Recorder.Report(&report, time.Now().Add(time.Minute))
	if len(report.UsageMinutes) != 1 || report.UsageMinutes[0].VM != NamePrefix+"greet" || len(report.VMDiagnostics) != 1 || report.VMDiagnostics[0].Text != "CPU limit" {
		t.Fatalf("report %+v %+v", report.UsageMinutes, report.VMDiagnostics)
	}
	first.Usage.Leave(usedVM(NamePrefix + "greet"))
}

// A VM whose diagnostics can't be read is deleted all the same.
func TestAJobVMThatDoesNotSayItsDiagnosticsIsDeleted(t *testing.T) {
	w := newWorld(t)
	m, logs := w.machine(oneSlot)
	readers(m)
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	w.fail = []string{"tart exec " + NamePrefix + "greet /usr/bin/sudo -n " + agentProgram + " " + vmusage.DiagnosticsCommand}
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if w.vm(NamePrefix+"greet") != nil || !strings.Contains(logs.String(), "the diagnostics of the job VM "+NamePrefix+"greet could not be read") {
		t.Fatalf("logged %s", logs.String())
	}
}

func waitUntil(t *testing.T, is func() bool) {
	t.Helper()
	for range 5000 {
		if is() {
			return
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatal("it never came")
}
