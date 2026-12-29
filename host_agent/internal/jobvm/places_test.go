package jobvm

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"
)

const ticketVM = "symphony-ticket-greet-1"

func (w *world) runs(name string) {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.vms[name] = &guest{state: "running", system: "darwin", runners: map[string]*guestRunner{}}
}

func TestTwoVMsThatStartAtOnceNeverTakeOnePlace(t *testing.T) {
	w := newWorld(t)
	w.vms["linux"] = &guest{state: "running", system: "linux"}
	m, _ := w.machine(DefaultSettings)
	ctx := context.Background()
	// ci-macos runs: one place is left.
	started, err := m.TakePlace(ctx, ticketVM)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := m.TakePlace(ctx, "symphony-ticket-greet-2"); !IsFull(err) {
		t.Fatalf("a second place: %v", err)
	}
	if _, err := m.makeVM(ctx, "greet"); !IsFull(err) {
		t.Fatalf("a job VM beside: %v", err)
	}
	if err := m.withoutCopy(w).MakeJobCopy(ctx); !IsFull(err) {
		t.Fatalf("the copy's making beside: %v", err)
	}
	// Its start failed: the place is free again, for one that starts and then runs, counted once.
	started()
	started, err = m.TakePlace(ctx, ticketVM)
	if err != nil {
		t.Fatal(err)
	}
	w.runs(ticketVM)
	if _, err := m.TakePlace(ctx, ticketVM); err != nil {
		t.Fatalf("its own place: %v", err)
	}
	started()
	if _, err := m.TakePlace(ctx, "symphony-ticket-greet-2"); !IsFull(err) {
		t.Fatalf("beside one that runs: %v", err)
	}
}

func (m *Machine) withoutCopy(w *world) *Machine {
	w.mu.Lock()
	defer w.mu.Unlock()
	delete(w.vms, jobCopy())
	return m
}

func TestATicketTakesThePlaceOfAJobVMOnlyWhileNoRunnerIsInIt(t *testing.T) {
	w := newWorld(t)
	m, logs := w.machine(DefaultSettings)
	ctx := context.Background()
	if _, err := m.ensureVM(ctx, "greet"); err != nil {
		t.Fatal(err)
	}
	m.mu.Lock()
	m.runners = map[string]record{"ghr_1": {Repository: "greet", Slot: 1}}
	m.mu.Unlock()
	if _, err := m.TakeTicketPlace(ctx, ticketVM); !IsFull(err) {
		t.Fatalf("beside a job: %v", err)
	}
	m.mu.Lock()
	m.runners = map[string]record{}
	m.mu.Unlock()
	started, err := m.TakeTicketPlace(ctx, ticketVM)
	if err != nil {
		t.Fatal(err)
	}
	defer started()
	if w.vms[NamePrefix+"greet"] != nil || m.vm != nil || !strings.Contains(logs.String(), "a ticket's VM takes its place") {
		t.Fatalf("the idle job VM stays: %s", logs)
	}
}

func TestTheMacSaysHowManyPlacesTicketsMayHave(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(DefaultSettings)
	places := func() int {
		t.Helper()
		count, err := m.TicketPlaces(context.Background(), "symphony-ticket-")
		if err != nil {
			t.Fatal(err)
		}
		return count
	}
	if got := places(); got != 1 {
		t.Fatalf("%d beside another VM of the Mac's", got)
	}
	// Tickets' VMs, the job VM and the copy's making come and go: they are what the places are for.
	w.runs(ticketVM)
	w.runs(NamePrefix + "greet")
	w.runs(copyMakingName)
	if got := places(); got != 1 {
		t.Fatalf("%d with the places' own VMs", got)
	}
	w.vms["ci-macos"].state = "stopped"
	if got := places(); got != 2 {
		t.Fatalf("%d with no other VM", got)
	}
}

func TestATicketsVMIsClonedFromAnOlderCopyWhileTheNewOneIsMade(t *testing.T) {
	w := newWorld(t).withoutJobCopy()
	older := JobCopyPrefix + "older"
	w.vms[older] = &guest{state: "stopped", system: "darwin"}
	w.vms["another"] = &guest{state: "running", system: "darwin"}
	m, _ := w.machine(DefaultSettings)
	ctx := context.Background()
	// One whose making never said what it offers can't be placed on.
	if _, _, err := m.UseCopy(ctx); err == nil || m.Offered(ctx) != nil {
		t.Fatalf("a copy that says nothing: %v", err)
	}
	if err := writeWhole(m.offeredPath(older), []byte(`{"node":"20"}`)); err != nil {
		t.Fatal(err)
	}
	name, done, err := m.UseCopy(ctx)
	if err != nil || name != older || m.Offered(ctx)["node"] != "20" {
		t.Fatalf("%q %v", name, err)
	}
	done()
	w.mu.Lock()
	w.vms["another"].state = "stopped"
	w.mu.Unlock()
	// The first look above started its making, and a look starts it again when that found no place.
	for deadline := time.Now().Add(10 * time.Second); ; time.Sleep(5 * time.Millisecond) {
		if name, done, err = m.UseCopy(ctx); err != nil {
			t.Fatal(err)
		}
		if name == jobCopy() || time.Now().After(deadline) {
			break
		}
		done()
	}
	done()
	if name != jobCopy() || m.Offered(ctx)["xcode"] != "27.1" {
		t.Fatalf("%q offers %v", name, m.Offered(ctx))
	}
}

func TestAWholeCopyIsUsedWhileItsMakingStillEnds(t *testing.T) {
	m, _ := newWorld(t).machine(DefaultSettings)
	m.copying.making = true
	name, done, err := m.UseCopy(context.Background())
	if err != nil || name != jobCopy() {
		t.Fatalf("%q %v", name, err)
	}
	done()
}

func TestACopyThatDoesNotSayWhatItOffersIsNotKept(t *testing.T) {
	w := newWorld(t).withoutJobCopy()
	w.fail = []string{"tart exec " + copyMakingName + " /usr/bin/sudo -n " + agentProgram + " " + CapabilitiesCommand}
	m, _ := w.machine(DefaultSettings)
	err := m.MakeJobCopy(context.Background())
	if err == nil || !strings.Contains(err.Error(), "what the job copy offers") || w.vms[jobCopy()] != nil {
		t.Fatalf("%v", err)
	}
	if errors.Is(err, errTwoMacOSVMs) {
		t.Fatal("told as full")
	}
}

func TestAVMDeletedWhileTheMacIsReadRunsNoMore(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(DefaultSettings)
	running, err := m.macOSRunning(context.Background(), map[string]string{"ci-macos": "running", "deleted": "running"})
	if err != nil || len(running) != 1 || !running["ci-macos"] {
		t.Fatalf("%v %v", running, err)
	}
	// One that still runs and can't be read is no answer.
	w.fail = []string{"tart get ci-macos"}
	if _, err := m.macOSRunning(context.Background(), map[string]string{"ci-macos": "running"}); err == nil {
		t.Fatal("a VM that can't be read was left out")
	}
}
