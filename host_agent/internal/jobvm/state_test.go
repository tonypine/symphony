package jobvm

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"log"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/githubrunner"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// The Mac's record of a job VM is its state: these tests hold that what an agent knew of a job VM, the next agent on the
// same Mac knows too, and that every doubt about one ends in its deletion.

// kept is the Mac's record of greet's job VM under m's folder.
func keptOf(t *testing.T, m *Machine, repository string) vmRecord {
	t.Helper()
	record, found := m.readVMRecord(NamePrefix + repository)
	if !found {
		t.Fatalf("no record of %s's job VM", repository)
	}
	return record
}

// said is a waiting hook that never blocks: what the starts of a test waited for, the first of them kept.
func said(m *Machine) <-chan string {
	waiting := make(chan string, 1)
	m.waiting = func(what string) {
		select {
		case waiting <- what:
		default:
		}
	}
	return waiting
}

// restarted is the agent of m started again: another Machine on the same folder, in the same world.
func restarted(w *world, m *Machine, settings Settings) *Machine {
	later, _ := w.machine(settings)
	later.Dir, later.AgentProgram = m.Dir, m.AgentProgram
	return later
}

// The record says making before the clone, and ready only once the VM's checks passed, the fence's last: an agent that
// starts while the fence is being checked finds a VM that is not ready, and deletes it.
func TestAJobVMsRecordSaysMakingUntilItsChecksPassed(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	w.mu.Lock()
	w.hold, w.holding, w.let = "tart clone "+jobCopy(), make(chan string, 1), make(chan struct{})
	w.mu.Unlock()
	started := make(chan error, 1)
	go func() { started <- m.Start(bounded(t), start("rnr_1", "greet")) }()
	<-w.holding
	if record := keptOf(t, m, "greet"); record.State != stateMaking || record.Copy != jobCopy() {
		t.Fatalf("before the clone, the record says %+v", record)
	}
	close(w.let)
	if err := <-started; err != nil {
		t.Fatal(err)
	}
	if record := keptOf(t, m, "greet"); record.State != stateReady {
		t.Fatalf("once it started, the record says %+v", record)
	}

	w = newWorld(t)
	m, _ = w.machine(oneSlot)
	w.mu.Lock()
	w.hold, w.holding, w.let = " fence ", make(chan string, 1), make(chan struct{})
	w.mu.Unlock()
	go func() { started <- m.Start(bounded(t), start("rnr_1", "greet")) }()
	<-w.holding
	if record := keptOf(t, m, "greet"); record.State != stateMaking {
		t.Fatalf("while its fence is checked, the record says %+v", record)
	}
	later := restarted(w, m, oneSlot)
	later.Recover(context.Background())
	if w.vm(NamePrefix+"greet") != nil {
		t.Fatal("an agent that started while the fence was checked kept the VM")
	}
	close(w.let)
	if err := <-started; err == nil || w.runner(NamePrefix+"greet", "rnr_1") != nil {
		t.Fatalf("a runner started in a VM that went: %v", err)
	}
}

// A spent job VM is still spent once the agent started again: no runner starts in it, a start for its repository waits
// for its last runner, and the VM is then deleted and a fresh one cloned. One with no runner left goes at the first look.
func TestASpentJobVMIsStillSpentOnceTheAgentStartedAgain(t *testing.T) {
	w := newWorld(t)
	earlier, _ := w.machine(Settings{Slots: 2})
	earlier.Keep([]string{"greet"}, time.Now())
	for _, id := range []string{"rnr_1", "rnr_2"} {
		if err := earlier.Start(context.Background(), start(id, "greet")); err != nil {
			t.Fatal(err)
		}
	}
	w.mu.Lock()
	w.vms[NamePrefix+"greet"].runners["rnr_1"].stubborn = true
	w.mu.Unlock()
	if err := earlier.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if record := keptOf(t, earlier, "greet"); record.State != stateSpent || record.Why != "a removal left a process in it" {
		t.Fatalf("the record says %+v", record)
	}

	m := restarted(w, earlier, Settings{Slots: 2})
	m.Keep([]string{"greet"}, time.Now())
	if found, there := listed(t, m, "rnr_2"); !there || !found.Running {
		t.Fatalf("the runner left in it: %+v", found)
	}
	waiting := said(m)
	started := make(chan error, 1)
	go func() { started <- m.Start(bounded(t), start("rnr_3", "greet")) }()
	if what := awaitWaiting(t, waiting, started); !strings.Contains(what, "takes no new runner (a removal left a process in it)") {
		t.Fatalf("waits for %q", what)
	}
	if w.count("tart clone") != 1 || w.runner(NamePrefix+"greet", "rnr_3") != nil {
		t.Fatal("a runner started in the spent VM, or a VM was cloned beside it")
	}
	if err := m.Remove(context.Background(), "rnr_2"); err != nil {
		t.Fatal(err)
	}
	if err := <-started; err != nil {
		t.Fatal(err)
	}
	if w.count("tart clone") != 2 || w.count("tart delete "+NamePrefix+"greet") != 1 || w.runner(NamePrefix+"greet", "rnr_3") == nil {
		t.Fatalf("\n%s", w.seen())
	}

	// Spent, and its last runner forgotten, when the agent ended: the next agent deletes it at its first look, though
	// Symphony keeps the repository's job VM.
	w = newWorld(t)
	earlier, _ = w.machine(oneSlot)
	if err := earlier.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	record := keptOf(t, earlier, "greet")
	record.State, record.Why = stateSpent, "a removal failed in it"
	if err := earlier.writeVMRecord(NamePrefix+"greet", record); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(filepath.Join(earlier.recordsDir(), "rnr_1.json")); err != nil {
		t.Fatal(err)
	}
	m = restarted(w, earlier, oneSlot)
	m.Keep([]string{"greet"}, time.Now())
	if found, err := m.List(context.Background()); err != nil || len(found) != 0 || w.vm(NamePrefix+"greet") != nil {
		t.Fatalf("listed %+v, %v; the spent VM: %v", found, err, w.vm(NamePrefix+"greet"))
	}
}

// After an agent's update the job copy is another: a job VM cloned from the earlier one keeps its runners to their end,
// takes no new one, and is deleted once none is left, whatever Symphony keeps. The new copy is made then.
func TestAJobVMClonedFromAnEarlierJobCopyTakesNoNewRunnerAndGoes(t *testing.T) {
	w := newWorld(t)
	earlier, _ := w.machine(Settings{Slots: 2})
	if err := earlier.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	if record := keptOf(t, earlier, "greet"); record.Copy != jobCopy() {
		t.Fatalf("the record names the job copy %q", record.Copy)
	}
	m, _ := w.machine(Settings{Slots: 2})
	m.Dir = earlier.Dir
	if err := os.WriteFile(m.AgentProgram, []byte("a later build"), 0o755); err != nil {
		t.Fatal(err)
	}
	m.Keep([]string{"greet"}, time.Now())
	if found, there := listed(t, m, "rnr_1"); !there || !found.Running {
		t.Fatalf("the runner left in it: %+v", found)
	}
	ctx, cancel := context.WithCancel(context.Background())
	m.waiting = func(string) { cancel() }
	err := m.Start(ctx, start("rnr_2", "greet"))
	if err == nil || !strings.Contains(err.Error(), "takes no new runner (it was cloned from a job copy that is no longer this agent's)") {
		t.Fatalf("err = %v", err)
	}
	m.waiting = nil
	if w.runner(NamePrefix+"greet", "rnr_2") != nil {
		t.Fatal("a runner started in a job VM of an earlier job copy")
	}
	if err := m.Remove(context.Background(), "rnr_2"); err != nil {
		t.Fatal(err)
	}
	if w.vm(NamePrefix+"greet") == nil {
		t.Fatal("deleted under its runner")
	}
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if w.vm(NamePrefix+"greet") != nil {
		t.Fatal("a job VM of an earlier job copy is kept with no runner left")
	}
	if said := awaitReady(t, m); len(said) != 1 || said[0] != makingCopy || w.vm(m.jobCopyName()) == nil {
		t.Fatalf("Ready said %q", said)
	}
}

// A deletion that fails is remembered: the record says deleting, Ready says which VM is left and why, no VM is made
// beside it, and every look tries again. An agent that starts meanwhile does not take the VM on: it deletes it.
func TestADeletionThatFailsIsRememberedAndTriedAgain(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	c := newClock(m)
	keep(m, c, "greet")
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	// Nothing of it can be stopped or deleted: it runs on, and its guest answers.
	w.mu.Lock()
	w.fail = []string{"launchctl bootout", "tart stop", "tart delete"}
	w.mu.Unlock()
	keep(m, c)
	if w.vm(NamePrefix+"greet") == nil {
		t.Fatal("the test's deletion did not fail")
	}
	if record := keptOf(t, m, "greet"); record.State != stateDeleting || record.Why != "Symphony keeps no job VM of greet, and none of its runners is left" {
		t.Fatalf("the record says %+v", record)
	}
	left := "This Mac's job VM " + NamePrefix + "greet is to be deleted (Symphony keeps no job VM of greet, and none of its runners is left) and could not be, so no other is made; it is tried again at every look: "
	if err := m.Ready(context.Background()); err == nil || !strings.HasPrefix(err.Error(), left) || !strings.Contains(err.Error(), "it failed") {
		t.Fatalf("Ready said %v", err)
	}
	for _, repository := range []string{"other", "greet"} {
		if err := m.Start(context.Background(), start("rnr_2", repository)); err == nil || !strings.HasPrefix(err.Error(), left) {
			t.Fatalf("a start for %s: %v", repository, err)
		}
		if err := m.Remove(context.Background(), "rnr_2"); err != nil {
			t.Fatal(err)
		}
	}
	if w.count("tart clone") != 1 {
		t.Fatalf("a VM was made beside one that is left:\n%s", w.seen())
	}

	later := restarted(w, m, oneSlot)
	later.Keep([]string{"greet"}, c.now)
	if err := later.Ready(context.Background()); err == nil || !strings.Contains(err.Error(), "is to be deleted (Its job VM was being deleted when the agent started again") {
		t.Fatalf("after the agent started again, Ready said %v", err)
	}
	if err := later.Start(context.Background(), start("rnr_3", "greet")); err == nil || w.runner(NamePrefix+"greet", "rnr_3") != nil {
		t.Fatalf("a runner started in a VM that was being deleted: %v", err)
	}
	if err := later.Remove(context.Background(), "rnr_3"); err != nil {
		t.Fatal(err)
	}

	w.mu.Lock()
	w.fail = nil
	w.mu.Unlock()
	deletions := w.count("tart delete " + NamePrefix + "greet")
	if err := later.Ready(context.Background()); err != nil || w.vm(NamePrefix+"greet") != nil {
		t.Fatalf("not deleted at the next look: %v", err)
	}
	if w.count("tart delete "+NamePrefix+"greet") != deletions+1 {
		t.Fatalf("\n%s", w.seen())
	}
	if _, found := later.readVMRecord(NamePrefix + "greet"); found {
		t.Fatal("the record of a deleted VM is left")
	}
	// The first agent's own look finds nothing left to delete, and is ready again.
	if err := m.Ready(context.Background()); err != nil {
		t.Fatal(err)
	}
}

// No job VM is cloned over one of its name that is left: it is deleted first.
func TestNoJobVMIsClonedOverOneThatIsLeft(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	if err := m.Ready(context.Background()); err != nil {
		t.Fatal(err)
	}
	w.mu.Lock()
	w.vms[NamePrefix+"greet"] = &guest{state: "stopped", system: "darwin", runners: map[string]*guestRunner{}}
	w.mu.Unlock()
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	seen := w.seen()
	deleted, cloned := strings.Index(seen, "tart delete "+NamePrefix+"greet"), strings.Index(seen, "tart clone "+jobCopy()+" "+NamePrefix+"greet")
	if deleted < 0 || cloned < deleted || w.runner(NamePrefix+"greet", "rnr_1") == nil {
		t.Fatalf("\n%s", seen)
	}

	// One that cannot be deleted: the start says so, and nothing is cloned.
	w = newWorld(t)
	m, _ = w.machine(oneSlot)
	if err := m.Ready(context.Background()); err != nil {
		t.Fatal(err)
	}
	w.mu.Lock()
	w.vms[NamePrefix+"greet"] = &guest{state: "stopped", system: "darwin", runners: map[string]*guestRunner{}}
	w.fail = []string{"tart delete"}
	w.mu.Unlock()
	err := m.Start(context.Background(), start("rnr_1", "greet"))
	if err == nil || !strings.HasPrefix(err.Error(), "A job VM "+NamePrefix+"greet is left on this Mac and could not be deleted, so none is made over it: ") || w.count("tart clone") != 0 {
		t.Fatalf("err = %v\n%s", err, w.seen())
	}
}

// A removal deletes all a job built, which takes longer than a short command has: the VM is kept for the next jobs.
func TestARemovalThatTakesLongerThanAShortCommandKeepsTheJobVM(t *testing.T) {
	w := newWorld(t)
	m, logs := w.machine(Settings{Slots: 2})
	keep(m, newClock(m), "greet")
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	m.AnswerWithin, m.RemoveWithin = 50*time.Millisecond, time.Minute
	w.mu.Lock()
	w.hold, w.holding, w.let = " remove ", make(chan string), make(chan struct{})
	w.mu.Unlock()
	removed := make(chan error, 1)
	go func() { removed <- m.Remove(context.Background(), "rnr_1") }()
	<-w.holding
	time.Sleep(2 * m.AnswerWithin)
	close(w.let)
	if err := <-removed; err != nil {
		t.Fatal(err)
	}
	m.AnswerWithin = time.Second
	if _, there := listed(t, m, "rnr_1"); there {
		t.Fatal("the runner is still held")
	}
	if record := keptOf(t, m, "greet"); record.State == stateSpent {
		t.Fatalf("the VM is given up: %+v\n%s", record, logs.String())
	}
}

// A removal that fails in a guest that answers, with whatever status, spends the VM as a leftover process does: the
// runner is forgotten, the VM goes once none of its runners is left, whatever Symphony keeps, and the Mac is free for
// another repository's jobs.
func TestARemovalThatFailsWhileTheGuestAnswersSpendsTheJobVM(t *testing.T) {
	w := newWorld(t)
	m, logs := w.machine(Settings{Slots: 2})
	c := newClock(m)
	keep(m, c, "greet")
	for _, id := range []string{"rnr_1", "rnr_2"} {
		if err := m.Start(context.Background(), start(id, "greet")); err != nil {
			t.Fatal(err)
		}
	}
	w.mu.Lock()
	w.vms[NamePrefix+"greet"].runners["rnr_1"].undeletable = true
	w.mu.Unlock()
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if _, there := listed(t, m, "rnr_1"); there || !strings.Contains(logs.String(), "Operation not permitted") {
		t.Fatalf("the runner is still held, or the failure not said:\n%s", logs.String())
	}
	if record := keptOf(t, m, "greet"); record.State != stateSpent || record.Why != "a removal failed in it" {
		t.Fatalf("the record says %+v", record)
	}
	if found, there := listed(t, m, "rnr_2"); !there || !found.Running || w.vm(NamePrefix+"greet") == nil {
		t.Fatalf("the VM went under its other runner: %+v", found)
	}
	// Twenty looks later it is still only spent: nothing counts towards a loss while the guest answers.
	for range 20 {
		c.pass(m.GuestWait)
		if _, err := m.List(context.Background()); err != nil {
			t.Fatal(err)
		}
	}
	if w.vm(NamePrefix+"greet") == nil {
		t.Fatal("a spent VM whose guest answers was lost")
	}
	keep(m, c, "greet")
	if err := m.Remove(context.Background(), "rnr_2"); err != nil {
		t.Fatal(err)
	}
	if w.vm(NamePrefix+"greet") != nil {
		t.Fatal("the spent VM is left with no runner in it")
	}
	if err := m.Start(context.Background(), start("rnr_3", "other")); err != nil {
		t.Fatalf("another repository's start: %v", err)
	}
}

// A removal that fails in a guest that does not answer keeps the runner's record: the VM is not spent by it, it is lost
// once it stayed silent for GuestWait (TestAJobVMWhoseGuestStopsAnsweringIsLost). A removal cut short by its caller
// judges nothing.
func TestARemovalThatFailsInASilentGuestOrIsCutShortSpendsNothing(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	c := newClock(m)
	keep(m, c, "greet")
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	w.mu.Lock()
	w.fail = []string{"tart exec " + NamePrefix + "greet"}
	w.mu.Unlock()
	if err := m.Remove(context.Background(), "rnr_1"); err == nil || !strings.Contains(err.Error(), "whose guest does not answer") {
		t.Fatalf("err = %v", err)
	}
	if record := keptOf(t, m, "greet"); record.State != stateReady {
		t.Fatalf("the record says %+v", record)
	}
	w.mu.Lock()
	w.fail = nil
	w.vms[NamePrefix+"greet"].runners["rnr_1"].undeletable = true
	w.mu.Unlock()
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := m.Remove(ctx, "rnr_1"); err == nil || !strings.Contains(err.Error(), "was cut short") {
		t.Fatalf("err = %v", err)
	}
	if record := keptOf(t, m, "greet"); record.State != stateReady {
		t.Fatalf("after a removal that was cut short, the record says %+v", record)
	}
	if _, there := listed(t, m, "rnr_1"); !there {
		t.Fatal("the runner was forgotten")
	}
}

// What an earlier agent left is found once that succeeded: while it cannot be read, a look, a start and a removal fail
// saying why, and the next that asks reads again.
func TestARecoveryThatFailsIsTriedAgainByWhoeverAsksNext(t *testing.T) {
	w := newWorld(t)
	earlier, _ := w.machine(oneSlot)
	if err := earlier.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	m, logs := w.machine(oneSlot)
	m.Dir = earlier.Dir
	w.mu.Lock()
	w.fail = []string{"tart list"}
	w.mu.Unlock()
	m.Recover(context.Background())
	why := "What an earlier agent left of this Mac's job VMs could not be read, and nothing is done with them until it is; it is read again at the next look: this Mac's VMs: "
	if !strings.Contains(logs.String(), why) {
		t.Fatalf("logged %q", logs.String())
	}
	if _, err := m.List(context.Background()); err == nil || !strings.HasPrefix(err.Error(), why) {
		t.Fatalf("List: %v", err)
	}
	if err := m.Start(context.Background(), start("rnr_2", "greet")); err == nil || !strings.HasPrefix(err.Error(), why) {
		t.Fatalf("Start: %v", err)
	}
	if err := m.Remove(context.Background(), "rnr_1"); err == nil || !strings.HasPrefix(err.Error(), why) {
		t.Fatalf("Remove: %v", err)
	}
	if err := m.Ready(context.Background()); err == nil || !strings.HasPrefix(err.Error(), why) {
		t.Fatalf("Ready: %v", err)
	}
	if _, err := os.Stat(filepath.Join(m.recordsDir(), "rnr_2.json")); !os.IsNotExist(err) {
		t.Fatal("a start that failed before anything was known left a record")
	}
	w.mu.Lock()
	w.fail = nil
	w.mu.Unlock()
	if found, there := listed(t, m, "rnr_1"); !there || !found.Running || w.count("tart clone") != 1 {
		t.Fatalf("%+v\n%s", found, w.seen())
	}
	if err := m.Start(context.Background(), start("rnr_2", "greet")); err == nil || !strings.Contains(err.Error(), "no free slot") {
		t.Fatalf("the VM left was not taken on: %v", err)
	}
}

// Only the runners that had a slot in a job VM are lost with it. A start that waits for a slot was never in it: once the
// VM is lost it goes on into the next one, is listed as it runs there, and its removal removes it there.
func TestAStartThatHasNoSlotYetGoesOnIntoTheNextJobVMWhenItsVMIsLost(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	c := newClock(m)
	keep(m, c, "greet")
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	w.end(NamePrefix+"greet", "rnr_1", "0", "Running job: build\n")
	waiting := said(m)
	started := make(chan error, 1)
	go func() { started <- m.Start(bounded(t), start("rnr_2", "greet")) }()
	if what := awaitWaiting(t, waiting, started); !strings.Contains(what, "a slot of greet's job VM") {
		t.Fatalf("waits for %q", what)
	}
	// The next VM's clone is held, to look at the runners between the loss and the new VM.
	w.mu.Lock()
	w.vms[NamePrefix+"greet"].state = "stopped"
	w.hold, w.holding, w.let = "tart clone "+jobCopy(), make(chan string, 1), make(chan struct{})
	w.mu.Unlock()
	if found, _ := listed(t, m, "rnr_1"); found.Running || !strings.HasPrefix(found.Why, "Its job VM stopped while it ran") {
		t.Fatalf("rnr_1 %+v", found)
	}
	<-w.holding
	m.mu.Lock()
	first, second := m.runners["rnr_1"], m.runners["rnr_2"]
	m.mu.Unlock()
	if first.Lost == "" || second.Lost != "" {
		t.Fatalf("lost with the VM: rnr_1 %q, rnr_2 %q", first.Lost, second.Lost)
	}
	close(w.let)
	if err := <-started; err != nil {
		t.Fatal(err)
	}
	if runner := w.runner(NamePrefix+"greet", "rnr_2"); runner == nil || runner.slot != "1" || w.count("tart clone") != 2 {
		t.Fatalf("the start did not go on into the next VM, in its first slot:\n%s", w.seen())
	}
	if found, there := listed(t, m, "rnr_2"); !there || !found.Running || found.Why != "" {
		t.Fatalf("rnr_2 %+v", found)
	}
	// The lost runner's record says so on disk: an agent that starts now reports it as this one does.
	later := restarted(w, m, oneSlot)
	if found, _ := listed(t, later, "rnr_1"); found.Running || !strings.HasPrefix(found.Why, "Its job VM stopped while it ran") {
		t.Fatalf("after the agent started again, rnr_1 %+v", found)
	}
	if err := m.Remove(context.Background(), "rnr_2"); err != nil {
		t.Fatal(err)
	}
	if w.count("tart exec "+NamePrefix+"greet /usr/bin/sudo -n /bin/sh -c "+removeScript+" remove 502 "+jobsFolder+" rnr_2 1") != 1 {
		t.Fatalf("rnr_2 was not removed from the VM it ran in:\n%s", w.seen())
	}
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
}

// A start for another repository is Symphony's word that it holds the Mac now. An idle job VM of the first repository,
// kept until then, is deleted there and the other's made.
func TestAStartForAnotherRepositoryTakesTheMacFromAnIdleJobVM(t *testing.T) {
	w := newWorld(t)
	m, logs := w.machine(oneSlot)
	c := newClock(m)
	keep(m, c, "greet")
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if w.vm(NamePrefix+"greet") == nil {
		t.Fatal("deleted while Symphony keeps it")
	}
	if err := m.Start(bounded(t), start("rnr_2", "other")); err != nil {
		t.Fatal(err)
	}
	if w.vm(NamePrefix+"greet") != nil || w.runner(NamePrefix+"other", "rnr_2") == nil {
		t.Fatalf("\n%s", w.seen())
	}
	if !strings.Contains(logs.String(), "deleted the job VM "+NamePrefix+"greet: Symphony started a runner of other on this Mac, and none of greet's is left") {
		t.Fatalf("logged %q", logs.String())
	}
}

// Symphony counts the Mac free for another repository the moment the first's last runner ended, and the Mac removes that
// runner only after the answer: a start for the other repository that comes while the removal goes on, or before it,
// waits for it, then takes the Mac. It is refused only while a runner of the first repository runs or starts.
func TestAStartForAnotherRepositoryWaitsForTheRemovalOfTheFirstsEndedRunners(t *testing.T) {
	// The removal goes on.
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	c := newClock(m)
	keep(m, c, "greet")
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	w.mu.Lock()
	w.hold, w.holding, w.let = " remove ", make(chan string, 1), make(chan struct{})
	w.mu.Unlock()
	removed := make(chan error, 1)
	go func() { removed <- m.Remove(context.Background(), "rnr_1") }()
	<-w.holding
	waiting := said(m)
	started := make(chan error, 1)
	go func() { started <- m.Start(bounded(t), start("rnr_2", "other")) }()
	if what := awaitWaiting(t, waiting, started); what != "the removal of greet's ended runners from this Mac's job VM" {
		t.Fatalf("waits for %q", what)
	}
	close(w.let)
	if err := <-removed; err != nil {
		t.Fatal(err)
	}
	if err := <-started; err != nil {
		t.Fatal(err)
	}
	if w.vm(NamePrefix+"greet") != nil || w.runner(NamePrefix+"other", "rnr_2") == nil {
		t.Fatalf("\n%s", w.seen())
	}

	// The runner ended, and its removal has not come yet.
	w = newWorld(t)
	m, _ = w.machine(oneSlot)
	c = newClock(m)
	keep(m, c, "greet")
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	w.end(NamePrefix+"greet", "rnr_1", "0", "Running job: build\n")
	waiting = said(m)
	go func() { started <- m.Start(bounded(t), start("rnr_2", "other")) }()
	if what := awaitWaiting(t, waiting, started); what != "the removal of greet's ended runners from this Mac's job VM" {
		t.Fatalf("waits for %q", what)
	}
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if err := <-started; err != nil {
		t.Fatal(err)
	}
	if w.vm(NamePrefix+"greet") != nil || w.runner(NamePrefix+"other", "rnr_2") == nil {
		t.Fatalf("\n%s", w.seen())
	}

	// A runner of the first repository starts (it has no slot yet): the other is refused at once.
	w = newWorld(t)
	m, _ = w.machine(oneSlot)
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	if err := m.Start(context.Background(), start("rnr_2", "greet")); err == nil {
		t.Fatal("a start past the slots")
	}
	m.waiting = func(what string) { t.Errorf("waited for %q", what) }
	if err := m.Start(context.Background(), start("rnr_3", "other")); err == nil || err.Error() != "greet's jobs hold this Mac's job VM." {
		t.Fatalf("err = %v", err)
	}
}

// The job copy's making counts every running macOS VM, a job VM on its way out among them. While this Mac's own job VM,
// which takes no new runner, holds the place a making needs, Ready says that, of that VM, and starts no making: nothing
// is cloned and nothing is kept as a failure, so the making starts at the first look after the VM went, not CopyRetry
// later.
func TestTwoMacOSVMsRunningIsSaidAndIsNoFailedMaking(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(Settings{Slots: 2})
	c := newClock(m)
	keep(m, c, "greet")
	for _, id := range []string{"rnr_1", "rnr_2"} {
		if err := m.Start(context.Background(), start(id, "greet")); err != nil {
			t.Fatal(err)
		}
	}
	w.mu.Lock()
	w.vms[NamePrefix+"greet"].runners["rnr_1"].stubborn = true
	// This build's job copy is not there (an agent's update names another).
	delete(w.vms, jobCopy())
	w.mu.Unlock()
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	clones := w.count("tart clone")
	going := "This Mac's job VM takes no new runner (a removal left a process in it) and goes once its jobs ended; its job copy is made then."
	for range 3 {
		if err := m.Ready(context.Background()); err == nil || err.Error() != going {
			t.Fatalf("with the spent job VM and another macOS VM running, Ready said %v", err)
		}
	}
	m.copying.mu.Lock()
	making, failure := m.copying.making, m.copying.failure
	m.copying.mu.Unlock()
	if making || failure != nil || w.count("tart clone") != clones {
		t.Fatalf("a making started, or failed: making %t, failure %v", making, failure)
	}
	if err := m.Remove(context.Background(), "rnr_2"); err != nil {
		t.Fatal(err)
	}
	c.pass(time.Minute)
	if said := awaitReady(t, m); len(said) != 1 || said[0] != makingCopy || w.vm(jobCopy()) == nil {
		t.Fatalf("once the job VM went, Ready said %q", said)
	}

	// A making that found two macOS VMs running when it came to it keeps no failure either.
	m.copying.mu.Lock()
	m.copying.making = true
	m.copying.mu.Unlock()
	m.madeJobCopy(errTwoMacOSVMs)
	m.copying.mu.Lock()
	making, failure = m.copying.making, m.copying.failure
	m.copying.mu.Unlock()
	if making || failure != nil {
		t.Fatalf("making %t, failure %v", making, failure)
	}
	m.madeJobCopy(errors.New("the set-up's copy could not be cloned"))
	m.copying.mu.Lock()
	failure = m.copying.failure
	m.copying.mu.Unlock()
	if failure == nil {
		t.Fatal("a making that failed kept no failure")
	}
}

// A runner whose launch has not ended, or that its VM has not shown running yet, is starting: a start past the slots
// fails at once then, as it does while the holder runs. Only a holder its VM showed to have ended is waited for.
func TestAStartPastTheSlotsOfARunnerThatIsStartingFailsAtOnce(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	w.mu.Lock()
	w.hold, w.holding, w.let = " launch ", make(chan string, 1), make(chan struct{})
	w.mu.Unlock()
	first := make(chan error, 1)
	go func() { first <- m.Start(bounded(t), start("rnr_1", "greet")) }()
	<-w.holding
	waiting := said(m)
	full := "greet's job VM has no free slot: it runs 1 jobs at once."
	if err := m.Start(bounded(t), start("rnr_2", "greet")); err == nil || err.Error() != full {
		t.Fatalf("while the holder's launch goes on: %v", err)
	}
	close(w.let)
	if err := <-first; err != nil {
		t.Fatal(err)
	}
	// Launched, and launchd has not started its job yet: the VM says it does not run, and has no status of it.
	w.mu.Lock()
	w.vms[NamePrefix+"greet"].runners["rnr_1"].running = false
	w.mu.Unlock()
	if err := m.Start(bounded(t), start("rnr_3", "greet")); err == nil || err.Error() != full {
		t.Fatalf("before the VM showed the holder running: %v", err)
	}
	select {
	case what := <-waiting:
		t.Fatalf("a start waited for %q", what)
	default:
	}
	for _, id := range []string{"rnr_2", "rnr_3"} {
		if err := m.Remove(context.Background(), id); err != nil {
			t.Fatal(err)
		}
	}
	// Shown running, then ended from outside, with no status: it awaits its removal, and so does the start.
	w.mu.Lock()
	w.vms[NamePrefix+"greet"].runners["rnr_1"].running = true
	w.mu.Unlock()
	if found, _ := listed(t, m, "rnr_1"); !found.Running {
		t.Fatalf("%+v", found)
	}
	w.mu.Lock()
	w.vms[NamePrefix+"greet"].runners["rnr_1"].running = false
	w.mu.Unlock()
	started := make(chan error, 1)
	go func() { started <- m.Start(bounded(t), start("rnr_4", "greet")) }()
	if what := awaitWaiting(t, waiting, started); !strings.Contains(what, "a slot of greet's job VM") {
		t.Fatalf("waits for %q", what)
	}
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if err := <-started; err != nil {
		t.Fatal(err)
	}
	// That the VM showed it running is on the Mac's record: an agent that starts again waits as this one did.
	w.mu.Lock()
	w.vms[NamePrefix+"greet"].runners["rnr_4"].running = true
	w.mu.Unlock()
	if found, _ := listed(t, m, "rnr_4"); !found.Running {
		t.Fatalf("%+v", found)
	}
	w.mu.Lock()
	w.vms[NamePrefix+"greet"].runners["rnr_4"].running = false
	w.mu.Unlock()
	later := restarted(w, m, oneSlot)
	waiting = said(later)
	go func() { started <- later.Start(bounded(t), start("rnr_5", "greet")) }()
	if what := awaitWaiting(t, waiting, started); !strings.Contains(what, "a slot of greet's job VM") {
		t.Fatalf("after the agent started again, waits for %q", what)
	}
	if err := later.Remove(context.Background(), "rnr_4"); err != nil {
		t.Fatal(err)
	}
	if err := <-started; err != nil {
		t.Fatal(err)
	}
}

// A start that waits for a slot is woken when Symphony says other settings, and looks at the VM's slots again: a slot
// Symphony added meanwhile is taken at once, though the ended runner still holds its own.
func TestAStartThatWaitsForASlotTakesOneThatWasAdded(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	var slots atomic.Int32
	slots.Store(1)
	m.Settings = func() Settings { return Settings{Slots: int(slots.Load())} }
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	w.end(NamePrefix+"greet", "rnr_1", "0", "Running job: build\n")
	waiting := said(m)
	started := make(chan error, 1)
	go func() { started <- m.Start(bounded(t), start("rnr_2", "greet")) }()
	awaitWaiting(t, waiting, started)
	// Symphony's answer said two slots: the agent keeps them, then tells the job VMs (Agent.keepJobVMSettings).
	slots.Store(2)
	m.SettingsChanged()
	if err := <-started; err != nil {
		t.Fatal(err)
	}
	if runner := w.runner(NamePrefix+"greet", "rnr_2"); runner == nil || runner.slot != "2" || w.runner(NamePrefix+"greet", "rnr_1") == nil {
		t.Fatalf("\n%s", w.seen())
	}
}

// The job starter put in the job copy is the program the copy is named for: the agent's program is hashed as it is sent,
// and a making whose program changed since the agent started (an update installed the next build at its path) fails,
// saying so, and keeps no copy.
func TestTheJobStarterPutInTheJobCopyIsTheProgramItIsNamedFor(t *testing.T) {
	w := newWorld(t).withoutJobCopy()
	m, _ := w.machine(oneSlot)
	name := m.jobCopyName()
	if err := os.WriteFile(m.AgentProgram, []byte("the next build, which an update installed"), 0o755); err != nil {
		t.Fatal(err)
	}
	err := m.MakeJobCopy(context.Background())
	if err == nil || !strings.Contains(err.Error(), "the job starter put in the job copy is not the program the copy is named for") ||
		!strings.Contains(err.Error(), "an update was installed") {
		t.Fatalf("err = %v", err)
	}
	if w.vm(name) != nil || w.vm(copyMakingName) != nil || m.copyMaking().Unfinished() {
		t.Fatalf("a job copy named for one build and holding another was kept:\n%s", w.seen())
	}
}

// A job VM set larger than the Mac is said by Ready, on the Mac's report, so no start is sent to fail on it. A job VM
// that is there takes its runners all the same: the settings are the next VM's.
func TestReadySaysAJobVMSetLargerThanTheMac(t *testing.T) {
	w := newWorld(t)
	settings := oneSlot
	m, _ := w.machine(oneSlot)
	m.Settings = func() Settings { return settings }
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	settings = Settings{CPUs: 8, MemoryMB: 62000, Slots: 1}
	if err := m.Ready(context.Background()); err != nil {
		t.Fatalf("with a job VM there: %v", err)
	}
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if err := m.Ready(context.Background()); err == nil ||
		err.Error() != "This Mac has 65536 MB of memory and keeps 4096 MB for itself; its job VM is set to 62000 MB: change it in Settings › Infrastructure." {
		t.Fatalf("err = %v", err)
	}
	settings = Settings{CPUs: 20, Slots: 1}
	if err := m.Ready(context.Background()); err == nil || err.Error() != "This Mac has 16 cores; its job VM is set to 20: change it in Settings › Infrastructure." {
		t.Fatalf("err = %v", err)
	}
}

// What the VM sends as the end of a runner's log is bounded before any of it is kept: a field longer than printedBytes
// of base64 is refused undecoded, and one that does not decode keeps nothing of what did.
func TestALogTheVMSendsIsBoundedBeforeAnyOfItIsKept(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	w.end(NamePrefix+"greet", "rnr_1", "0", "done\n")
	m.mu.Lock()
	vm := m.vm
	m.mu.Unlock()
	most := base64.StdEncoding.EncodedLen(printedBytes)
	for _, sent := range []struct{ field, why string }{
		{strings.Repeat("QUFB", most/4+1), "more than the"},
		{strings.Repeat("QUFB", most/4-1) + "!AAA", "no base64"},
		{strings.Repeat("QUFB", 200_000) + "!", "more than the"},
	} {
		w.mu.Lock()
		w.listExtra = "runner rnr_1 no 0 no " + sent.field + "\n"
		w.mu.Unlock()
		inside, err := m.readRunners(context.Background(), vm)
		if err != nil {
			t.Fatal(err)
		}
		if runner := inside["rnr_1"]; runner.printed != "" || runner.printedErr == nil || !strings.Contains(runner.printedErr.Error(), sent.why) {
			t.Fatalf("a field of %d bytes: kept %d bytes, %v", len(sent.field), len(runner.printed), runner.printedErr)
		}
		if found, _ := listed(t, m, "rnr_1"); !strings.Contains(found.Output, "What it printed could not be read: ") {
			t.Fatalf("%+v", found)
		}
	}
	// As much as was asked for is taken.
	w.mu.Lock()
	w.listExtra = "runner rnr_1 no 0 no " + base64.StdEncoding.EncodeToString([]byte(strings.Repeat("x", printedBytes))) + "\n"
	w.mu.Unlock()
	if inside, err := m.readRunners(context.Background(), vm); err != nil || len(inside["rnr_1"].printed) != printedBytes || inside["rnr_1"].printedErr != nil {
		t.Fatalf("%d bytes, %v, %v", len(inside["rnr_1"].printed), inside["rnr_1"].printedErr, err)
	}
}

// Of what tart said as it ran a VM, only the end is read: its log grows for the VM's life.
func TestOnlyTheEndOfTartsRunLogIsRead(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	if err := os.MkdirAll(m.vmFolder(), 0o700); err != nil {
		t.Fatal(err)
	}
	log := m.runLog(NamePrefix + "greet")
	if err := os.WriteFile(log, []byte(strings.Repeat("a line softnet wrote\n", 100_000)+"softnet: permission denied\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if end := EndOfFile(log, runSaidBytes); len(end) != runSaidBytes || !strings.HasSuffix(end, "softnet: permission denied\n") {
		t.Fatalf("read %d bytes", len(end))
	}
	if said := m.runSaid(NamePrefix + "greet"); !strings.HasPrefix(said, "; tart run said: ") || !strings.HasSuffix(said, "softnet: permission denied") || len(said) > 1600 {
		t.Fatalf("%d bytes: %q", len(said), said)
	}
	if err := os.WriteFile(log, []byte("short\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if said := m.runSaid(NamePrefix + "greet"); said != "; tart run said: short" {
		t.Fatalf("%q", said)
	}
	if said := m.runSaid(NamePrefix + "none"); said != "" {
		t.Fatalf("%q", said)
	}
}

// A runner's launch has its own time: a guest that does not end it within LaunchWithin is not waited for, the start
// fails saying so, and the VM takes no other runner and goes once those in it ended.
func TestALaunchThatDoesNotEndSpendsTheJobVM(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(Settings{Slots: 2})
	c := newClock(m)
	keep(m, c, "greet")
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	// A time that is over at once: the launch is killed before it did anything.
	m.LaunchWithin = -time.Second
	err := m.Start(context.Background(), start("rnr_2", "greet"))
	if err == nil || !strings.HasPrefix(err.Error(), "The runner's launch in the job VM did not end within -1s, so the job VM takes no other runner and is deleted once those in it ended: ") {
		t.Fatalf("err = %v", err)
	}
	if record := keptOf(t, m, "greet"); record.State != stateSpent || record.Why != "its guest did not end the launch of GitHub runner rnr_2 within -1s" {
		t.Fatalf("the record says %+v", record)
	}
	// What Runners does with a start that failed.
	if err := m.Remove(context.Background(), "rnr_2"); err != nil {
		t.Fatal(err)
	}
	m.LaunchWithin = time.Minute
	waiting := said(m)
	started := make(chan error, 1)
	go func() { started <- m.Start(bounded(t), start("rnr_3", "greet")) }()
	if what := awaitWaiting(t, waiting, started); !strings.Contains(what, "takes no new runner (its guest did not end the launch") {
		t.Fatalf("waits for %q", what)
	}
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if err := <-started; err != nil {
		t.Fatal(err)
	}
	if w.count("tart clone") != 2 || w.count("tart delete "+NamePrefix+"greet") != 1 {
		t.Fatalf("\n%s", w.seen())
	}
	// A launch cut short by its caller (Symphony stopped the runner) spends nothing.
	ctx, cancel := context.WithTimeout(context.Background(), -time.Second)
	defer cancel()
	if err := m.Start(ctx, start("rnr_4", "greet")); err == nil || strings.Contains(err.Error(), "did not end within") {
		t.Fatalf("err = %v", err)
	}
	if record := keptOf(t, m, "greet"); record.State != stateReady {
		t.Fatalf("after a start its caller cut short, the record says %+v", record)
	}
}

// A job whose code was not its repository's ran in the job VM (GitHub gave a fork's job to a runner before Symphony
// stopped it): the VM is spent, the Mac's record says so and an agent that starts again knows it, and the repository's
// cache disk, which that job could write to, goes with the VM. The next job VM gets a fresh one.
func TestAJobVMThatRanCodeNotItsRepositorysIsSpentAndItsCacheDiskGoesWithIt(t *testing.T) {
	w := newWorld(t)
	earlier, logs := w.machine(Settings{Slots: 3, CacheGB: 1})
	earlier.Keep([]string{"greet"}, time.Now())
	for _, id := range []string{"rnr_1", "rnr_2", "rnr_4"} {
		if err := earlier.Start(context.Background(), start(id, "greet")); err != nil {
			t.Fatal(err)
		}
	}
	// The two beside it run a job of the repository's each: they run it to its end.
	w.mu.Lock()
	w.vms[NamePrefix+"greet"].runners["rnr_2"].log = "2026-12-22 14:00:00Z: Running job: build\n"
	w.vms[NamePrefix+"greet"].runners["rnr_4"].log = "2026-12-22 14:00:00Z: Running job: test\n"
	w.mu.Unlock()
	disk := filepath.Join(earlier.Dir, "job-caches", "greet.img")
	// A runner that never had a slot in the VM changed nothing in it.
	if err := earlier.Distrust(context.Background(), "rnr_9"); err != nil {
		t.Fatal(err)
	}
	if record := keptOf(t, earlier, "greet"); record.State != stateReady || record.Untrusted {
		t.Fatalf("the record says %+v", record)
	}
	if err := earlier.Distrust(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if record := keptOf(t, earlier, "greet"); record.State != stateSpent || !record.Untrusted ||
		record.Why != "GitHub runner rnr_1 ran a job whose code is not its repository's in it" {
		t.Fatalf("the record says %+v", record)
	}
	if !strings.Contains(logs.String(), "goes with its cache disk once none of its runners is left") {
		t.Fatalf("logged %q", logs.String())
	}
	// Its removal finds nothing to end: the VM is spent all the same.
	if err := earlier.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(disk); err != nil || w.vm(NamePrefix+"greet") == nil {
		t.Fatalf("the VM or its cache disk went under the runner left in it: %v", err)
	}

	m := restarted(w, earlier, Settings{Slots: 3, CacheGB: 1})
	m.Keep([]string{"greet"}, time.Now())
	// The Mac's record is written again from what the agent that started again knows (a runner removed whole is no
	// longer named in it): it still says a job whose code was not the repository's ran in the VM.
	if err := m.Remove(context.Background(), "rnr_4"); err != nil {
		t.Fatal(err)
	}
	if record := keptOf(t, m, "greet"); !record.Untrusted || record.State != stateSpent || slices.Contains(record.Runners, "rnr_4") {
		t.Fatalf("once the agent started again and a runner left, the record says %+v", record)
	}
	waiting := said(m)
	started := make(chan error, 1)
	go func() { started <- m.Start(bounded(t), start("rnr_3", "greet")) }()
	if what := awaitWaiting(t, waiting, started); !strings.Contains(what, "ran a job whose code is not its repository's") {
		t.Fatalf("waits for %q", what)
	}
	attached := w.count("hdiutil attach")
	if err := m.Remove(context.Background(), "rnr_2"); err != nil {
		t.Fatal(err)
	}
	if err := <-started; err != nil {
		t.Fatal(err)
	}
	if w.count("tart delete "+NamePrefix+"greet") != 1 || w.count("hdiutil attach") != attached+1 || w.runner(NamePrefix+"greet", "rnr_3") == nil {
		t.Fatalf("the VM was not deleted, or the next one was given the cache disk the job wrote to:\n%s", w.seen())
	}

	// The runner ended and was removed before Symphony's stop said it, and the agent started again since: the VM it ran in,
	// idle and kept, is known by the Mac's record to have held it, and goes at once, with its cache disk.
	w = newWorld(t)
	earlier, _ = w.machine(Settings{Slots: 1, CacheGB: 1})
	earlier.Keep([]string{"greet"}, time.Now())
	if err := earlier.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	if err := earlier.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if w.vm(NamePrefix+"greet") == nil {
		t.Fatal("deleted while Symphony keeps it")
	}
	m = restarted(w, earlier, Settings{Slots: 1, CacheGB: 1})
	m.Keep([]string{"greet"}, time.Now())
	if err := m.Distrust(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(m.Dir, "job-caches", "greet.img")); !os.IsNotExist(err) || w.vm(NamePrefix+"greet") != nil {
		t.Fatalf("the VM or its cache disk is left: %v", err)
	}
}

// The Mac's own job VM that takes no new runner frees its place itself, so it is no reason to refuse a start: Symphony's
// start, which asks Ready first (githubrunner.Runners), reaches the job VMs, waits for the spent VM's last runner and
// starts its runner in the next VM, beside the other macOS VM this Mac runs.
func TestAStartSymphonySendsWaitsForTheMacsOwnSpentJobVM(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(Settings{Slots: 2})
	c := newClock(m)
	keep(m, c, "greet")
	for _, id := range []string{"rnr_1", "rnr_2"} {
		if err := m.Start(context.Background(), start(id, "greet")); err != nil {
			t.Fatal(err)
		}
	}
	w.mu.Lock()
	w.vms[NamePrefix+"greet"].runners["rnr_1"].stubborn = true
	w.mu.Unlock()
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if record := keptOf(t, m, "greet"); record.State != stateSpent {
		t.Fatalf("the record says %+v", record)
	}
	if err := m.Ready(context.Background()); err != nil {
		t.Fatalf("with its own spent job VM and one other macOS VM running, Ready said %v", err)
	}

	// changes are the reports the runners ask for: one as a start begins, one as it ends.
	changes := make(chan struct{}, 16)
	runners := &githubrunner.Runners{
		Machine:   m,
		Configure: func(context.Context, string) (string, error) { return secret, nil },
		MemoryMB:  func() int { return 0 }, CPUs: func() float64 { return 0 }, DiskGB: func() int { return 0 },
		Changed: func() { changes <- struct{}{} },
		Log:     log.New(io.Discard, "", 0),
	}
	waiting := said(m)
	data, _ := json.Marshal(map[string]string{"runner_id": "rnr_3", "repository": "greet"})
	if err := runners.Handle(bounded(t), commands.Command{Type: githubrunner.StartType, Data: data}); err != nil {
		t.Fatal(err)
	}
	<-changes
	select {
	case what := <-waiting:
		if !strings.Contains(what, "takes no new runner (a removal left a process in it)") {
			t.Fatalf("waits for %q", what)
		}
	case <-changes:
		t.Fatalf("the start ended without waiting: %+v", runners.Reported(context.Background()))
	}
	if err := m.Remove(context.Background(), "rnr_2"); err != nil {
		t.Fatal(err)
	}
	<-changes
	reported := runners.Reported(context.Background())
	if len(reported) != 1 || reported[0].ID != "rnr_3" || reported[0].State != manifest.GitHubRunnerRunning {
		t.Fatalf("reported %+v", reported)
	}
	if w.count("tart clone") != 2 || w.count("tart delete "+NamePrefix+"greet") != 1 || w.runner(NamePrefix+"greet", "rnr_3") == nil {
		t.Fatalf("\n%s", w.seen())
	}
}

// Two macOS VMs that are not this Mac's job VM on its way out are said as that, by Ready and by a job VM's making
// alike: nothing is cloned, and no record of a job VM is left.
func TestTwoOtherMacOSVMsRunningRefuseAJobVM(t *testing.T) {
	w := newWorld(t)
	w.vms["symphony-host"] = &guest{state: "running", system: "darwin", runners: map[string]*guestRunner{}}
	m, _ := w.machine(oneSlot)
	if err := m.Ready(context.Background()); err == nil || err.Error() != twoMacOSVMs {
		t.Fatalf("Ready said %v", err)
	}
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err == nil || err.Error() != twoMacOSVMs {
		t.Fatalf("a start said %v", err)
	}
	if _, found := m.readVMRecord(NamePrefix + "greet"); found || w.count("tart clone") != 0 || w.vm(NamePrefix+"greet") != nil {
		t.Fatalf("a job VM was made, or a record of one left:\n%s", w.seen())
	}
}

// A job VM's record names the runners that have a slot in it, not every runner it ever had: one removed whole leaves
// it, and is remembered among the last runners that left a job VM, a bounded list. One whose removal failed stays named
// to the VM's end.
func TestAJobVMsRecordNamesOnlyTheRunnersInIt(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(Settings{Slots: 2})
	c := newClock(m)
	keep(m, c, "greet")
	for _, id := range []string{"rnr_1", "rnr_2", "rnr_3", "rnr_4"} {
		if err := m.Start(context.Background(), start(id, "greet")); err != nil {
			t.Fatal(err)
		}
		if record := keptOf(t, m, "greet"); !slices.Equal(record.Runners, []string{id}) {
			t.Fatalf("with %s alone in it, the record names %q", id, record.Runners)
		}
		if err := m.Remove(context.Background(), id); err != nil {
			t.Fatal(err)
		}
		if record := keptOf(t, m, "greet"); len(record.Runners) != 0 {
			t.Fatalf("once %s was removed, the record names %q", id, record.Runners)
		}
	}
	if past := m.readPast(); len(past) != 4 || past[3] != (pastRunner{ID: "rnr_4", Repository: "greet"}) {
		t.Fatalf("the runners that left: %+v", past)
	}
	// A removal that fails leaves what the Mac cannot vouch for: the VM's record names the runner to its end.
	for _, id := range []string{"rnr_5", "rnr_6"} {
		if err := m.Start(context.Background(), start(id, "greet")); err != nil {
			t.Fatal(err)
		}
	}
	w.mu.Lock()
	w.vms[NamePrefix+"greet"].runners["rnr_5"].undeletable = true
	w.mu.Unlock()
	if err := m.Remove(context.Background(), "rnr_5"); err != nil {
		t.Fatal(err)
	}
	if record := keptOf(t, m, "greet"); !slices.Equal(record.Runners, []string{"rnr_5", "rnr_6"}) {
		t.Fatalf("after a removal that failed, the record names %q", record.Runners)
	}
	// Deleted, its runners are past runners of the repository's too.
	if err := m.Remove(context.Background(), "rnr_6"); err != nil {
		t.Fatal(err)
	}
	if w.vm(NamePrefix+"greet") != nil || !slices.Contains(m.readPast(), pastRunner{ID: "rnr_5", Repository: "greet"}) {
		t.Fatalf("the spent VM is left, or its runners are not remembered: %+v", m.readPast())
	}
	// Only the last pastRunners are remembered.
	for number := range pastRunners + 5 {
		if err := m.remember("other", "old_"+itoa(number)); err != nil {
			t.Fatal(err)
		}
	}
	if past := m.readPast(); len(past) != pastRunners || past[0].ID != "old_5" || past[pastRunners-1].ID != "old_"+itoa(pastRunners+4) {
		t.Fatalf("%d runners remembered, from %s", len(past), past[0].ID)
	}
}

// Another repository's start takes the Mac from an idle job VM only when its own can be made: with the job VM set
// larger than the Mac, or no job copy, the start says why and the first repository's VM stays, and takes its next runner.
func TestAnIdleJobVMStaysWhenTheOtherRepositorysCannotBeMade(t *testing.T) {
	w := newWorld(t)
	settings := oneSlot
	m, _ := w.machine(oneSlot)
	m.Settings = func() Settings { return settings }
	c := newClock(m)
	keep(m, c, "greet")
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	settings = Settings{CPUs: 8, MemoryMB: 62000, Slots: 1, CacheGB: 1}
	err := m.Start(context.Background(), start("rnr_2", "other"))
	if err == nil || !strings.HasPrefix(err.Error(), "This Mac has 65536 MB of memory and keeps 4096 MB for itself; its job VM is set to 62000 MB") {
		t.Fatalf("err = %v", err)
	}
	if w.vm(NamePrefix+"greet") == nil || w.count("tart delete") != 0 || keptOf(t, m, "greet").State != stateReady {
		t.Fatalf("the first repository's job VM went for one that could not be made:\n%s", w.seen())
	}
	if err := m.Remove(context.Background(), "rnr_2"); err != nil {
		t.Fatal(err)
	}

	// The job copy is gone, and its last making failed: no making starts beside the test.
	settings = oneSlot
	w.mu.Lock()
	delete(w.vms, jobCopy())
	w.mu.Unlock()
	m.copying.mu.Lock()
	m.copying.failure, m.copying.failedAt = errors.New("the set-up's copy could not be cloned"), c.now
	m.copying.mu.Unlock()
	err = m.Start(context.Background(), start("rnr_3", "other"))
	if err == nil || !strings.HasPrefix(err.Error(), "This Mac could not make its job VM's copy, and tries again at ") {
		t.Fatalf("err = %v", err)
	}
	if w.vm(NamePrefix+"greet") == nil || w.count("tart delete") != 0 {
		t.Fatalf("the first repository's job VM went for one that could not be made:\n%s", w.seen())
	}
	if err := m.Remove(context.Background(), "rnr_3"); err != nil {
		t.Fatal(err)
	}
	if err := m.Start(context.Background(), start("rnr_4", "greet")); err != nil || w.count("tart clone") != 1 {
		t.Fatalf("the VM that stayed did not take its repository's next runner: %v", err)
	}
}

// A guest that answers the listing and ends no removal is never silent for long, and is lost all the same: once no
// removal of a runner ended for GuestWait, counted from the first that failed so, its VM is deleted, the runner is
// forgotten, and the Mac is free for another repository's jobs.
func TestAGuestThatAnswersTheListingAndEndsNoRemovalIsLost(t *testing.T) {
	w := newWorld(t)
	m, logs := w.machine(oneSlot)
	c := newClock(m)
	keep(m, c, "greet")
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	w.end(NamePrefix+"greet", "rnr_1", "0", "Running job: build\n")
	// The removal fails, and the guest answers nothing but the listing: what a job, an administrator in it, can make.
	w.mu.Lock()
	w.vms[NamePrefix+"greet"].runners["rnr_1"].undeletable = true
	w.fail = []string{"tart exec " + NamePrefix + "greet /usr/bin/true"}
	w.mu.Unlock()
	for range 4 {
		if found, there := listed(t, m, "rnr_1"); !there || found.Why != "" {
			t.Fatalf("listed %+v", found)
		}
		if err := m.Remove(context.Background(), "rnr_1"); err == nil || !strings.Contains(err.Error(), "whose guest does not answer") {
			t.Fatalf("before GuestWait is over: %v", err)
		}
		c.pass(m.GuestWait / 4)
	}
	if w.vm(NamePrefix+"greet") == nil {
		t.Fatal("lost before GuestWait was over")
	}
	if _, there := listed(t, m, "rnr_1"); !there {
		t.Fatal("the runner was forgotten")
	}
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatalf("GuestWait after the first removal that failed: %v", err)
	}
	if _, there := listed(t, m, "rnr_1"); there || w.vm(NamePrefix+"greet") != nil {
		t.Fatalf("the runner is still held, or its VM still there:\n%s", w.seen())
	}
	if !strings.Contains(logs.String(), "Its job VM ended no removal of GitHub runner rnr_1 for 1s, whatever else its guest answered") {
		t.Fatalf("logged %q", logs.String())
	}
	if err := m.Start(bounded(t), start("rnr_2", "other")); err != nil {
		t.Fatalf("another repository's start: %v", err)
	}
}

// A deletion that failed is tried again at a start, with no look between: the start deletes what is left and makes its
// job VM.
func TestAStartTriesAgainADeletionThatFailed(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	w.mu.Lock()
	w.fail = []string{"launchctl bootout", "tart stop", "tart delete"}
	w.mu.Unlock()
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if record := keptOf(t, m, "greet"); record.State != stateDeleting || w.vm(NamePrefix+"greet") == nil {
		t.Fatalf("the test's deletion did not fail: %+v", record)
	}
	w.mu.Lock()
	w.fail = nil
	w.mu.Unlock()
	if err := m.Start(context.Background(), start("rnr_2", "other")); err != nil {
		t.Fatalf("a start once the deletion can be done: %v", err)
	}
	if w.vm(NamePrefix+"greet") != nil || w.runner(NamePrefix+"other", "rnr_2") == nil {
		t.Fatalf("\n%s", w.seen())
	}
}

// While a runner of the first repository runs, another repository's start is refused at once: it waits for nothing.
// While one of the first repository's starts and has no slot yet, with none in the VM, the VM is not deleted under it.
func TestAStartForAnotherRepositoryIsRefusedWhileARunnerOfTheFirstRunsOrStarts(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	c := newClock(m)
	keep(m, c, "greet")
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	waited := said(m)
	held := "greet's jobs hold this Mac's job VM."
	if err := m.Start(bounded(t), start("rnr_2", "other")); err == nil || err.Error() != held {
		t.Fatalf("while a runner of greet runs: %v", err)
	}
	select {
	case what := <-waited:
		t.Fatalf("the start waited for %q", what)
	default:
	}
	for _, id := range []string{"rnr_2", "rnr_1"} {
		if err := m.Remove(context.Background(), id); err != nil {
			t.Fatal(err)
		}
	}
	// A start of greet's that has its record and no slot yet, as Start keeps it before it looks for the VM.
	m.mu.Lock()
	err := m.keep("rnr_3", record{Repository: "greet"})
	m.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	if err := m.Start(bounded(t), start("rnr_4", "other")); err == nil || err.Error() != held {
		t.Fatalf("while a runner of greet starts: %v", err)
	}
	if w.vm(NamePrefix+"greet") == nil || w.vm(NamePrefix+"other") != nil || w.count("tart delete") != 0 {
		t.Fatalf("the job VM was deleted under a runner that starts:\n%s", w.seen())
	}
}
