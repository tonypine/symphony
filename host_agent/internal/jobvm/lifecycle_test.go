package jobvm

import (
	"context"
	"errors"
	"strconv"
	"strings"
	"testing"
	"time"
)

// clock is a time a test moves.
type clock struct{ now time.Time }

func (c *clock) Now() time.Time        { return c.now }
func (c *clock) pass(by time.Duration) { c.now = c.now.Add(by) }
func newClock(m *Machine) *clock {
	c := &clock{now: time.Date(2026, 12, 22, 14, 0, 0, 0, time.UTC)}
	m.Now = c.Now
	return c
}
func keep(m *Machine, c *clock, r ...string) { m.Keep(append([]string{}, r...), c.now) }

// Symphony says which job VMs to keep: one with no runner left stays while its answer names the repository, and the next
// runner of it starts in the same VM; it goes once an answer does not name it.
func TestAJobVMStaysWhileSymphonyKeepsItAndGoesWhenItNoLongerDoes(t *testing.T) {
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
	keep(m, c, "greet", "other")
	if w.vm(NamePrefix+"greet") == nil {
		t.Fatal("deleted while Symphony keeps it")
	}
	if err := m.Start(context.Background(), start("rnr_2", "greet")); err != nil {
		t.Fatal(err)
	}
	if err := m.Remove(context.Background(), "rnr_2"); err != nil {
		t.Fatal(err)
	}
	if w.count("tart clone "+jobCopy()) != 1 {
		t.Fatalf("the next runner did not start in the same VM:\n%s", w.seen())
	}
	keep(m, c)
	if w.vm(NamePrefix+"greet") != nil {
		t.Fatal("kept once Symphony no longer keeps it")
	}
}

// Before Symphony's first answer since the agent's start, a job VM with no runner left stays; with no answer for KeepFor,
// whether one came or not, it goes: Symphony is away, and it is not kept for nobody.
func TestAJobVMStaysUntilTheFirstAnswerAndGoesWithNoAnswerForTenMinutes(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	m.keeping = keeping{}
	c := newClock(m)
	m.started = c.now
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	c.pass(9 * time.Minute)
	if _, err := m.List(context.Background()); err != nil || w.vm(NamePrefix+"greet") == nil {
		t.Fatalf("deleted before Symphony's first answer: %v", err)
	}
	c.pass(2 * time.Minute)
	if _, err := m.List(context.Background()); err != nil || w.vm(NamePrefix+"greet") != nil {
		t.Fatalf("kept with no answer for 11 minutes: %v", err)
	}

	// Kept by an answer, then none for 10 minutes.
	if err := m.Start(context.Background(), start("rnr_2", "greet")); err != nil {
		t.Fatal(err)
	}
	keep(m, c, "greet")
	if err := m.Remove(context.Background(), "rnr_2"); err != nil {
		t.Fatal(err)
	}
	c.pass(10 * time.Minute)
	if err := m.Ready(context.Background()); err != nil || w.vm(NamePrefix+"greet") == nil {
		t.Fatalf("deleted at 10 minutes: %v", err)
	}
	c.pass(time.Second)
	if _, err := m.List(context.Background()); err != nil || w.vm(NamePrefix+"greet") != nil {
		t.Fatalf("kept with no answer for over 10 minutes: %v", err)
	}
}

// A Symphony that says nothing of the job VMs to keep (nil) has the job VM go with its last runner, as before.
func TestWithASymphonyThatNamesNoJobVMToKeepTheVMGoesWithItsLastRunner(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	c := newClock(m)
	keep(m, c, "greet")
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	m.Keep(nil, c.now)
	if w.vm(NamePrefix+"greet") == nil {
		t.Fatal("deleted under its runner")
	}
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if w.vm(NamePrefix+"greet") != nil {
		t.Fatal("kept after its last runner")
	}
}

// Symphony ends a runner and places the repository's next job in the same instant, and the Mac removes the runner only
// after the answer (Taken). A start in between, its one slot held by the ended runner, waits for that removal, then takes
// the slot in the same VM.
func TestTheNextStartWaitsForTheEndedRunnersRemovalAndTakesItsSlot(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	c := newClock(m)
	keep(m, c, "greet")
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	w.end(NamePrefix+"greet", "rnr_1", "0", "Running job: build\n")
	waiting := make(chan string, 1)
	m.waiting = func(what string) { waiting <- what }
	started := make(chan error, 1)
	go func() { started <- m.Start(bounded(t), start("rnr_2", "greet")) }()
	if what := awaitWaiting(t, waiting, started); !strings.Contains(what, "a slot of greet's job VM") || w.runner(NamePrefix+"greet", "rnr_2") != nil {
		t.Fatalf("waits for %q", what)
	}
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if err := <-started; err != nil {
		t.Fatal(err)
	}
	if runner := w.runner(NamePrefix+"greet", "rnr_2"); runner == nil || runner.slot != "1" || w.count("tart clone "+jobCopy()) != 1 {
		t.Fatalf("\n%s", w.seen())
	}
}

// A start that comes while a removal in the same VM goes on waits for it and takes the slot it frees: it never fails for a
// removal that has not finished.
func TestAStartWaitsForARemovalThatGoesOn(t *testing.T) {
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
	waiting := make(chan string, 1)
	m.waiting = func(what string) { waiting <- what }
	started := make(chan error, 1)
	go func() { started <- m.Start(bounded(t), start("rnr_2", "greet")) }()
	if what := awaitWaiting(t, waiting, started); !strings.Contains(what, "a slot of greet's job VM") {
		t.Fatalf("waits for %q", what)
	}
	close(w.let)
	if err := <-removed; err != nil {
		t.Fatal(err)
	}
	if err := <-started; err != nil {
		t.Fatal(err)
	}
	if runner := w.runner(NamePrefix+"greet", "rnr_2"); runner == nil || runner.slot != "1" {
		t.Fatalf("\n%s", w.seen())
	}
}

// With every slot held by runners that run, a start asks for more than the VM runs: it fails at once, saying so.
func TestAStartPastTheSlotsOfRunningRunnersFailsAtOnce(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	m.waiting = func(what string) { t.Errorf("waited for %q", what) }
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	if err := m.Start(context.Background(), start("rnr_2", "greet")); err == nil || err.Error() != "greet's job VM has no free slot: it runs 1 jobs at once." {
		t.Fatalf("err = %v", err)
	}
}

// Symphony sends a runner's start again while it waits for it: a start for a runner the Mac holds, for its repository, does
// nothing (nothing starts twice, and nothing is removed); one for another repository is refused.
func TestASecondStartForAHeldRunnerDoesNothing(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(Settings{Slots: 2})
	for range 2 {
		if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
			t.Fatal(err)
		}
	}
	if w.count("tart exec -i "+NamePrefix+"greet /usr/bin/sudo -n /bin/sh -c "+launchScript) != 1 {
		t.Fatalf("started twice:\n%s", w.seen())
	}
	if found, there := listed(t, m, "rnr_1"); !there || !found.Running {
		t.Fatalf("%+v", found)
	}
	if err := m.Start(context.Background(), start("rnr_1", "other")); err == nil || !strings.Contains(err.Error(), "is on this Mac already, for greet") {
		t.Fatalf("err = %v", err)
	}
	if err := m.Start(context.Background(), start("rnr_1/../x", "greet")); err == nil || err.Error() != `"rnr_1/../x" is no runner's id` {
		t.Fatalf("err = %v", err)
	}
}

// A job VM tart says runs, whose guest does not answer: a command into it that fails is not yet a loss; once it has not
// answered for GuestWait in all, it is lost: its runners are ended with why, it is deleted, and another repository's jobs
// may start.
func TestAJobVMWhoseGuestStopsAnsweringIsLost(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	c := newClock(m)
	keep(m, c, "greet")
	for _, id := range []string{"rnr_1"} {
		if err := m.Start(context.Background(), start(id, "greet")); err != nil {
			t.Fatal(err)
		}
	}
	w.mu.Lock()
	w.fail = []string{"tart exec " + NamePrefix + "greet"}
	w.mu.Unlock()
	if _, err := m.List(context.Background()); err == nil {
		t.Fatal("listed a VM that does not answer")
	}
	c.pass(m.GuestWait / 2)
	if err := m.Remove(context.Background(), "rnr_1"); err == nil || w.vm(NamePrefix+"greet") == nil {
		t.Fatalf("lost before GuestWait: %v", err)
	}
	c.pass(m.GuestWait)
	found, there := listed(t, m, "rnr_1")
	if !there || found.Running || !strings.Contains(found.Why, "Its job VM stopped answering for") || !strings.Contains(found.Why, "it failed") {
		t.Fatalf("%+v", found)
	}
	if w.vm(NamePrefix+"greet") != nil {
		t.Fatal("the silent VM is left")
	}
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	w.mu.Lock()
	w.fail = nil
	w.mu.Unlock()
	if err := m.Start(context.Background(), start("rnr_2", "other")); err != nil {
		t.Fatal(err)
	}
}

// A guest that answers again is no longer counted silent: GuestWait counts from its last failure since it last answered.
func TestAGuestThatAnswersAgainIsNotLost(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	c := newClock(m)
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	w.mu.Lock()
	w.fail = []string{"tart exec " + NamePrefix + "greet"}
	w.mu.Unlock()
	if _, err := m.List(context.Background()); err == nil {
		t.Fatal("listed")
	}
	w.mu.Lock()
	w.fail = nil
	w.mu.Unlock()
	c.pass(m.GuestWait * 2)
	if _, err := m.List(context.Background()); err != nil {
		t.Fatal(err)
	}
	w.mu.Lock()
	w.fail = []string{"tart exec " + NamePrefix + "greet"}
	w.mu.Unlock()
	if _, err := m.List(context.Background()); err == nil || w.vm(NamePrefix+"greet") == nil {
		t.Fatalf("lost at its first failure since it answered: %v", err)
	}
}

// A loss found late, for a job VM that went and was made again under the same name, leaves the new one alone.
func TestALateLossOfAnEarlierJobVMLeavesTheNewOneAlone(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	c := newClock(m)
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	m.mu.Lock()
	earlier := m.vm
	m.mu.Unlock()
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if err := m.Start(context.Background(), start("rnr_2", "greet")); err != nil {
		t.Fatal(err)
	}
	m.mu.Lock()
	earlier.silentSince = c.now.Add(-time.Hour)
	m.mu.Unlock()
	if _, gone := m.lostVM(context.Background(), earlier, errors.New("a late failure")); !gone {
		t.Fatal("the earlier VM is not gone")
	}
	if w.vm(NamePrefix+"greet") == nil || w.count("tart delete "+NamePrefix+"greet") != 1 {
		t.Fatalf("the new VM was deleted:\n%s", w.seen())
	}
	if found, there := listed(t, m, "rnr_2"); !there || !found.Running {
		t.Fatalf("%+v", found)
	}
}

// While the job copy's making goes on, or once it failed, a start into the job VM that is there works: Ready is nil, and
// no new VM is needed. Without a VM, Ready says how the making stands.
func TestAJobVMThatIsThereTakesRunnersWhileItsCopyIsRemade(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(Settings{Slots: 3})
	c := newClock(m)
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	w.mu.Lock()
	delete(w.vms, jobCopy())
	w.mu.Unlock()
	// A making goes on.
	m.copying.mu.Lock()
	m.copying.making = true
	m.copying.mu.Unlock()
	if err := m.Ready(context.Background()); err != nil {
		t.Fatal(err)
	}
	if err := m.Start(context.Background(), start("rnr_2", "greet")); err != nil {
		t.Fatal(err)
	}
	// The making failed.
	m.copying.mu.Lock()
	m.copying.making, m.copying.failure, m.copying.failedAt = false, errors.New("the set-up's copy could not be cloned"), c.now
	m.copying.mu.Unlock()
	if err := m.Ready(context.Background()); err != nil {
		t.Fatal(err)
	}
	if err := m.Start(context.Background(), start("rnr_3", "greet")); err != nil {
		t.Fatal(err)
	}
	if second, third := w.runner(NamePrefix+"greet", "rnr_2"), w.runner(NamePrefix+"greet", "rnr_3"); second == nil || second.slot != "2" || third == nil || third.slot != "3" ||
		w.count("tart clone") != 1 {
		t.Fatalf("\n%s", w.seen())
	}
	// Without a VM, Ready says how the making stands, and nothing is cloned before its wait is over.
	for _, id := range []string{"rnr_1", "rnr_2", "rnr_3"} {
		if err := m.Remove(context.Background(), id); err != nil {
			t.Fatal(err)
		}
	}
	if err := m.Ready(context.Background()); err == nil || err.Error() != "This Mac could not make its job VM's copy, and tries again at 14:10: the set-up's copy could not be cloned" ||
		w.count("tart clone") != 1 {
		t.Fatalf("err = %v\n%s", err, w.seen())
	}
}

// The job copy's making counts a running job VM as one of macOS's two: with the tickets' VM and a job VM running, it does
// not start a third.
func TestTheJobCopysMakingCountsARunningJobVM(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	w.mu.Lock()
	delete(w.vms, jobCopy())
	w.mu.Unlock()
	clones := w.count("tart clone")
	if err := m.MakeJobCopy(context.Background()); !errors.Is(err, errTwoMacOSVMs) || err.Error() != twoMacOSVMs || w.count("tart clone") != clones {
		t.Fatalf("err = %v\n%s", err, w.seen())
	}
}

// The fence check tries, as the job's user, the agent's listener at each of the Mac's own addresses besides the gateway:
// one that answers fails the start, naming the address, and the VM is deleted. An address that is no IPv4 address is
// refused before the VM is asked.
func TestTheFenceCheckTriesEveryAddressOfTheMac(t *testing.T) {
	w := newWorld(t)
	w.addresses = []string{"192.168.64.1", "192.168.50.140", "10.0.0.7"}
	m, _ := w.machine(oneSlot)
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(w.seen(), " fence ") || !strings.Contains(w.seen(), " "+DesktopUser+" 192.168.64.1 192.168.50.140 10.0.0.7\n") {
		t.Fatalf("\n%s", w.seen())
	}
	if !strings.Contains(fenceScript, `/usr/bin/sudo -n -u "$user" /usr/bin/nc -z -G 3 -w 3 "$address" "$port"`) {
		t.Fatal("the Mac's addresses are not tried as the job's user")
	}

	reached := newWorld(t)
	reached.addresses, reached.reached = []string{"192.168.50.140"}, map[string]bool{"192.168.50.140": true}
	m, _ = reached.machine(oneSlot)
	err := m.Start(context.Background(), start("rnr_1", "greet"))
	if err == nil || !strings.Contains(err.Error(), "The job VM reached this Mac at 192.168.50.140 port ") ||
		!strings.Contains(err.Error(), "its network fence does not hold.") || reached.vm(NamePrefix+"greet") != nil {
		t.Fatalf("err = %v", err)
	}

	odd := newWorld(t)
	odd.addresses = []string{"192.168.50.140; touch /x"}
	m, _ = odd.machine(oneSlot)
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err == nil || !strings.Contains(err.Error(), "is no IPv4 address") ||
		strings.Contains(odd.seen(), " fence ") {
		t.Fatalf("err = %v", err)
	}
}

// A job VM is never set to more than the Mac has: a start that would make one says what to change.
func TestAStartRefusesAJobVMLargerThanTheMac(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(Settings{CPUs: 20, Slots: 1})
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err == nil ||
		err.Error() != "This Mac has 16 cores; its job VM is set to 20: change it in Settings › Infrastructure." {
		t.Fatalf("err = %v", err)
	}
	m, _ = w.machine(Settings{CPUs: 8, MemoryMB: 62000, Slots: 1})
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err == nil ||
		err.Error() != "This Mac has 65536 MB of memory and keeps 4096 MB for itself; its job VM is set to 62000 MB: change it in Settings › Infrastructure." {
		t.Fatalf("err = %v", err)
	}
	if w.count("tart clone") != 0 {
		t.Fatal("cloned a VM the Mac cannot give")
	}
}

// What the VM says is checked as what it must be: a status that is no small number is none, a runner it was not asked of is
// not taken, and only the end of a long log comes, while whether it took a job is told from the whole of it.
func TestWhatTheVMSaysIsCheckedAndBounded(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	w.listExtra = "runner rnr_planted yes - yes -\n"
	long := "2026-12-18 20:37:50Z: Running job: build\n" + strings.Repeat("x", 3*printedBytes) + "\nthe end\n"
	w.end(NamePrefix+"greet", "rnr_1", "99999", long)
	found, _ := listed(t, m, "rnr_1")
	if found.Running || !found.TookJob || found.Status != 137 || !strings.Contains(found.Why, "ended without saying how") || !strings.Contains(found.Output, "the end") {
		t.Fatalf("%+v", found)
	}
	if !strings.Contains(listScript, "/usr/bin/tail -c "+itoa(printedBytes)+" ") {
		t.Fatal("the listing does not bound the log at printedBytes")
	}
	if !strings.HasSuffix(w.seen(), " list 502 "+jobsFolder+" rnr_1") && !strings.Contains(w.seen(), " list 502 "+jobsFolder+" rnr_1\n") {
		t.Fatalf("the runners asked of are not the Mac's:\n%s", w.seen())
	}
	m.mu.Lock()
	vm := m.vm
	m.mu.Unlock()
	if inside, err := m.readRunners(context.Background(), vm); err != nil || len(inside) != 1 || len(listedNow(t, m)) != 1 {
		t.Fatalf("%+v %v", inside, err)
	}

}

// The desktop user's uid, which goes into launchd's domain names, is taken only as the number it must be.
func TestAUIDThatIsNoNumberIsRefused(t *testing.T) {
	w := newWorld(t)
	w.uid = "502; rm -rf /"
	m, _ := w.machine(oneSlot)
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err == nil || !strings.Contains(err.Error(), "which is no uid") ||
		w.vm(NamePrefix+"greet") != nil {
		t.Fatalf("err = %v", err)
	}
}

func itoa(number int) string { return strconv.Itoa(number) }

// listedNow is what List says now.
func listedNow(t *testing.T, m *Machine) []string {
	t.Helper()
	found, err := m.List(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	var ids []string
	for _, runner := range found {
		ids = append(ids, runner.ID)
	}
	return ids
}

// bounded is a context for a start a test waits on: a rule broken makes it fail in seconds, not hang.
func bounded(t *testing.T) context.Context {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	t.Cleanup(cancel)
	return ctx
}

// awaitWaiting is what a start in a test said it waits for; a start that ended without waiting fails the test.
func awaitWaiting(t *testing.T, waiting <-chan string, started <-chan error) string {
	t.Helper()
	select {
	case what := <-waiting:
		return what
	case err := <-started:
		t.Fatalf("the start ended without waiting: %v", err)
		return ""
	}
}
