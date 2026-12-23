package jobvm

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// Once a job whose code was not its repository's ran in a job VM, no other job of the repository starts in it.

// tookJob has runner id of greet's job VM have printed that GitHub gave it a job.
func tookJob(w *world, id string) {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.vms[NamePrefix+"greet"].runners[id].log = "2026-12-22 14:00:00Z: Running job: build\n"
}

// cacheOf is whether repository's cache disk is on the Mac.
func cacheOf(t *testing.T, m *Machine, repository string) bool {
	t.Helper()
	_, err := os.Stat(filepath.Join(m.Dir, "job-caches", repository+".img"))
	if err != nil && !os.IsNotExist(err) {
		t.Fatal(err)
	}
	return err == nil
}

// The runners of a distrusted job VM that took no job yet are stopped and forgotten at once: none takes a job of the
// repository's in that VM. One that runs a job runs it to its end, and the VM goes, with its cache disk, after it.
func TestTheRunnersOfADistrustedJobVMThatTookNoJobAreStoppedAtOnce(t *testing.T) {
	w := newWorld(t)
	m, logs := w.machine(Settings{Slots: 3, CacheGB: 1})
	m.Keep([]string{"greet"}, time.Now())
	for _, id := range []string{"rnr_1", "rnr_2", "rnr_3"} {
		if err := m.Start(context.Background(), start(id, "greet")); err != nil {
			t.Fatal(err)
		}
	}
	tookJob(w, "rnr_1")
	tookJob(w, "rnr_2")
	if err := m.Distrust(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if _, there := listed(t, m, "rnr_3"); there || w.runner(NamePrefix+"greet", "rnr_3") != nil {
		t.Fatalf("the runner that took no job is still there:\n%s", w.seen())
	}
	if !strings.Contains(logs.String(), "stopped GitHub runner rnr_3, which had taken no job") {
		t.Fatalf("logged %q", logs.String())
	}
	for _, id := range []string{"rnr_1", "rnr_2"} {
		if found, there := listed(t, m, id); !there || !found.Running || w.runner(NamePrefix+"greet", id) == nil {
			t.Fatalf("%s, which runs a job, was stopped: %+v", id, found)
		}
	}
	if record := keptOf(t, m, "greet"); record.State != stateSpent || !record.Untrusted {
		t.Fatalf("the record says %+v", record)
	}
	for _, id := range []string{"rnr_1", "rnr_2"} {
		if err := m.Remove(context.Background(), id); err != nil {
			t.Fatal(err)
		}
	}
	if w.vm(NamePrefix+"greet") != nil || cacheOf(t, m, "greet") {
		t.Fatal("the VM or its cache disk is left with no runner in it")
	}

	// One that cannot be stopped is said: the stop that told the Mac fails with why.
	w = newWorld(t)
	m, _ = w.machine(Settings{Slots: 2, CacheGB: 1})
	for _, id := range []string{"rnr_1", "rnr_2"} {
		if err := m.Start(context.Background(), start(id, "greet")); err != nil {
			t.Fatal(err)
		}
	}
	w.mu.Lock()
	w.fail = []string{"tart exec " + NamePrefix + "greet /usr/bin/sudo -n /bin/sh -c " + listScript}
	w.mu.Unlock()
	err := m.Distrust(context.Background(), "rnr_1")
	if err == nil || !strings.HasPrefix(err.Error(), "The runners of the job VM "+NamePrefix+"greet could not be read, so those that took no job yet were not stopped: ") {
		t.Fatalf("err = %v", err)
	}
	if record := keptOf(t, m, "greet"); record.State != stateSpent || !record.Untrusted {
		t.Fatalf("the record says %+v", record)
	}
}

// A runner whose launch goes on while its job VM is distrusted is stopped by its own start, before it takes a job: the
// start fails saying so, and nothing of the runner is left.
func TestARunnerLaunchedWhileItsJobVMIsDistrustedIsStoppedByItsStart(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(Settings{Slots: 2, CacheGB: 1})
	m.Keep([]string{"greet"}, time.Now())
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	tookJob(w, "rnr_1")
	w.mu.Lock()
	w.hold, w.holding, w.let = " launch ", make(chan string, 1), make(chan struct{})
	w.mu.Unlock()
	started := make(chan error, 1)
	go func() { started <- m.Start(bounded(t), start("rnr_2", "greet")) }()
	<-w.holding
	if err := m.Distrust(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	close(w.let)
	err := <-started
	if err == nil || !strings.HasPrefix(err.Error(), "greet's job VM ran a job whose code is not its repository's while the runner started, so the runner was stopped before it took a job") {
		t.Fatalf("err = %v", err)
	}
	if _, there := listed(t, m, "rnr_2"); there || w.runner(NamePrefix+"greet", "rnr_2") != nil {
		t.Fatalf("the runner launched in the distrusted VM is still there:\n%s", w.seen())
	}
	if found, there := listed(t, m, "rnr_1"); !there || !found.Running {
		t.Fatalf("rnr_1 %+v", found)
	}
}

// Symphony's word may come once the VM the runner ran in is no longer the job VM. What is done is then what is true of
// the repository's cache disk, and said: a VM that is being deleted takes the disk with it; a VM that is gone leaves the
// disk to be deleted here; the repository's next VM, which mounts it, is spent as the first would have been.
func TestDistrustOfARunnerWhoseJobVMWentSaysAndDoesWhatIsTrue(t *testing.T) {
	// It is being deleted (Symphony no longer keeps it) as the word comes.
	w := newWorld(t)
	m, logs := w.machine(Settings{Slots: 1, CacheGB: 1})
	c := newClock(m)
	keep(m, c, "greet")
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	m.mu.Lock()
	first := m.vm
	m.mu.Unlock()
	w.mu.Lock()
	w.deleting, w.release = make(chan string, 1), make(chan struct{})
	w.mu.Unlock()
	settled := make(chan struct{})
	go func() { keep(m, c); close(settled) }()
	<-w.deleting
	// What Distrust found is no longer the job VM: nothing is spent by it.
	if spent, err := m.spend(first, "too late", true); spent || err != nil {
		t.Fatalf("a VM that went was spent: %t, %v", spent, err)
	}
	waiting := said(m)
	told := make(chan error, 1)
	go func() { told <- m.Distrust(context.Background(), "rnr_1") }()
	if what := awaitWaiting(t, waiting, told); what != "the job VM's making or deletion" {
		t.Fatalf("waits for %q", what)
	}
	close(w.release)
	<-settled
	if err := <-told; err != nil {
		t.Fatal(err)
	}
	if w.vm(NamePrefix+"greet") != nil || cacheOf(t, m, "greet") {
		t.Fatal("the cache disk the job could write to is kept")
	}
	if said := logs.String(); !strings.Contains(said, "in a job VM of greet that is gone: greet's cache disk was deleted") ||
		strings.Contains(said, "goes with its cache disk once none of its runners is left") {
		t.Fatalf("logged %q", said)
	}
	// A runner the Mac's records say nothing of changed nothing.
	if err := m.Distrust(context.Background(), "rnr_9"); err != nil || !strings.Contains(logs.String(), "GitHub runner rnr_9, whose job ran code that is not its repository's, had no slot in a job VM this Mac knows of: nothing is spent") {
		t.Fatalf("%v; logged %q", err, logs.String())
	}

	// Its deletion failed: the record says it is not trusted, and the deletion that succeeds takes the disk.
	w = newWorld(t)
	m, logs = w.machine(Settings{Slots: 1, CacheGB: 1})
	c = newClock(m)
	keep(m, c, "greet")
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	w.mu.Lock()
	w.fail = []string{"launchctl bootout", "tart stop", "tart delete"}
	w.mu.Unlock()
	keep(m, c)
	if err := m.Distrust(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if record := keptOf(t, m, "greet"); record.State != stateDeleting || !record.Untrusted || !cacheOf(t, m, "greet") {
		t.Fatalf("the record says %+v", record)
	}
	if !strings.Contains(logs.String(), "is being deleted already: greet's cache disk goes with it") {
		t.Fatalf("logged %q", logs.String())
	}
	w.mu.Lock()
	w.fail = nil
	w.mu.Unlock()
	if err := m.Ready(context.Background()); err != nil || w.vm(NamePrefix+"greet") != nil || cacheOf(t, m, "greet") {
		t.Fatalf("the VM or the cache disk is left: %v", err)
	}

	// It was lost while the job ran, and the repository's next VM mounts the disk the job wrote to: that VM is spent,
	// its runner that took no job stopped, and it goes with the disk.
	w = newWorld(t)
	m, _ = w.machine(Settings{Slots: 1, CacheGB: 1})
	c = newClock(m)
	keep(m, c, "greet")
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	w.mu.Lock()
	w.vms[NamePrefix+"greet"].state = "stopped"
	w.mu.Unlock()
	if found, _ := listed(t, m, "rnr_1"); !strings.HasPrefix(found.Why, "Its job VM stopped while it ran") {
		t.Fatalf("rnr_1 %+v", found)
	}
	if err := m.Start(context.Background(), start("rnr_2", "greet")); err != nil {
		t.Fatal(err)
	}
	if err := m.Distrust(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if _, there := listed(t, m, "rnr_2"); there || w.vm(NamePrefix+"greet") != nil || cacheOf(t, m, "greet") {
		t.Fatalf("the next VM, its runner or the cache disk is left:\n%s", w.seen())
	}
}

// Symphony says again, at each look until the runner ended, that a runner's job ran code that was not its repository's.
// Once the cache disk that job could write to was deleted, the word says nothing of the repository's next job VM: it is
// not spent, its runner goes on and its new cache disk stays.
func TestAWordSaidAgainOfARunnerAlreadyDealtWithSpendsNoLaterJobVM(t *testing.T) {
	w := newWorld(t)
	m, logs := w.machine(Settings{Slots: 1, CacheGB: 1})
	c := newClock(m)
	keep(m, c, "greet")
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	keep(m, c)
	if err := m.Distrust(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if w.vm(NamePrefix+"greet") != nil || cacheOf(t, m, "greet") {
		t.Fatal("the job VM or the cache disk the job could write to is kept")
	}
	keep(m, c, "greet")
	if err := m.Start(context.Background(), start("rnr_2", "greet")); err != nil {
		t.Fatal(err)
	}
	if err := m.Distrust(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if record := keptOf(t, m, "greet"); record.State != stateReady || record.Untrusted || !cacheOf(t, m, "greet") {
		t.Fatalf("the next job VM's record says %+v", record)
	}
	if found, there := listed(t, m, "rnr_2"); !there || !found.Running {
		t.Fatalf("the next job VM's runner: %+v, there %t", found, there)
	}
	if !strings.Contains(logs.String(), "GitHub runner rnr_1, whose job ran code that is not its repository's, had no slot in a job VM this Mac knows of: nothing is spent") {
		t.Fatalf("logged %q", logs.String())
	}
}
