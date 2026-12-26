package jobvm

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/hostvm"
	"github.com/tonypine/symphony/host_agent/internal/tart"
)

// awaitReady asks Ready until it is nil, and answers what it said before.
func awaitReady(t *testing.T, m *Machine) []string {
	t.Helper()
	var said []string
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(time.Millisecond) {
		err := m.Ready(context.Background())
		if err == nil {
			return said
		}
		if len(said) == 0 || said[len(said)-1] != err.Error() {
			said = append(said, err.Error())
		}
		if time.Now().After(deadline) {
			t.Fatalf("never ready: %q", said)
		}
	}
}

func TestTheJobCopysNameIsTheSetUpCopysWithTheRecipesVersion(t *testing.T) {
	setUp := tart.CopyName(image)
	name := JobCopyName(setUp, "starter")
	if !regexp.MustCompile(`^symphony\.job\.71d9dc1d6c46\.[0-9a-f]{12}\.[0-9a-f]{12}$`).MatchString(name) ||
		name != "symphony.job."+strings.TrimPrefix(setUp, "symphony.set-up.")+"."+recipeVersion("starter") {
		t.Fatalf("%s from %s", name, setUp)
	}
	if JobCopyName("symphony.set-up.0123456789ab."+hostvm.SetUpVersion("darwin"), "starter") == name {
		t.Fatal("another set-up names the same job copy")
	}
}

// The job starter is the agent's own program: a new build of it names a new job copy, which is made in its turn. Its
// digest is read once.
func TestANewAgentBuildNamesANewJobCopy(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	if m.jobCopyName() != jobCopy() {
		t.Fatalf("%s, not %s", m.jobCopyName(), jobCopy())
	}
	if err := os.WriteFile(m.AgentProgram, []byte("a later build"), 0o755); err != nil {
		t.Fatal(err)
	}
	if m.jobCopyName() != jobCopy() {
		t.Fatal("the job starter's digest was read again")
	}
	later, _ := w.machine(oneSlot)
	if err := os.WriteFile(later.AgentProgram, []byte("a later build"), 0o755); err != nil {
		t.Fatal(err)
	}
	if later.jobCopyName() == jobCopy() {
		t.Fatal("a new agent build names the same job copy")
	}
	if said := awaitReady(t, later); len(said) != 1 || said[0] != makingCopy || w.vm(later.jobCopyName()) == nil {
		t.Fatalf("Ready said %q; the new job copy: %v", said, w.vm(later.jobCopyName()))
	}
	if copied := w.vm(later.jobCopyName()); copied.starter != "a later build" {
		t.Fatalf("its job starter %q", copied.starter)
	}
}

// A release that changes the set-up finds the Mac with an earlier one's copy: the job copy is made from it all the same,
// brought up by this agent's own set-up, with the Mac's images folder there for an Xcode it may need.
func TestTheJobCopyIsMadeFromAnEarlierSetUpsCopy(t *testing.T) {
	w := newWorld(t).withoutJobCopy()
	m, _ := w.machine(oneSlot)
	const earlier = "symphony.set-up.0123456789ab.0123456789ab"
	w.mu.Lock()
	w.vms[earlier] = w.vms[tart.CopyName(image)]
	delete(w.vms, tart.CopyName(image))
	w.mu.Unlock()
	if said := awaitReady(t, m); len(said) != 1 || said[0] != makingCopy {
		t.Fatalf("Ready said %q", said)
	}
	seen := w.seen()
	if copied := w.vm(jobCopy()); copied == nil || !slices.Contains(copied.recipe, "set-up") || !strings.Contains(seen, "tart clone "+earlier+" "+copyMakingName) {
		t.Fatalf("%+v from\n%s", copied, seen)
	}
}

// The job copy is made once, beside, from the set-up's copy: Ready says so meanwhile, and a VM of it is set up as root
// through tart exec, run behind the fence with no cache disk, shut down and kept. Every job VM is cloned from it.
func TestTheJobCopyIsMadeOnceFromTheSetUpCopyAndEveryJobVMIsClonedFromIt(t *testing.T) {
	w := newWorld(t).withoutJobCopy()
	m, _ := w.machine(oneSlot)
	if said := awaitReady(t, m); len(said) != 1 || said[0] != "This Mac is making its job VM's copy." {
		t.Fatalf("Ready said %q", said)
	}
	setUp, name := tart.CopyName(image), jobCopy()
	seen := w.seen()
	inOrder := []string{
		"tart clone " + setUp + " " + copyMakingName,
		"launchctl bootstrap gui/501 " + filepath.Join(m.Dir, "job-vms", copyMakingName+".plist"),
		"tart exec " + copyMakingName + " /usr/bin/true",
		"tart exec -i " + copyMakingName + " /usr/bin/sudo -n /bin/sh -c " + starterScript + " starter " + JobStarter + " " + agentProgram + " " + buildCommand,
		"tart exec " + copyMakingName + " /usr/bin/sudo -n " + agentProgram + " set-up",
		"tart exec " + copyMakingName + " /usr/bin/sudo -n " + agentProgram + " desktop-user",
		"tart exec " + copyMakingName + " /usr/bin/sudo -n " + agentProgram + " provision-desktop",
		"tart exec " + copyMakingName + " /usr/bin/sudo -n /bin/sh -c " + homeScript + " home " + DesktopUser + " /Users/" + DesktopUser,
		"tart exec " + copyMakingName + " /usr/bin/sudo -n /bin/sh -c " + administratorScript + " administrator " + DesktopUser,
		"tart exec " + copyMakingName + " /usr/bin/sudo -n /bin/sh -c " + networkScript + " network " + desktopPfRules + " " + desktopPfDaemon + " " +
			desktopPfLabel + " " + desktopPfAnchor,
		"tart exec " + copyMakingName + " /usr/bin/sudo -n /bin/sh -c " + grantsScript + " grants " + JobStarter + " " + tccDatabase,
		"tart exec " + copyMakingName + " /usr/bin/sudo -n /bin/sh -c " + grantsScript + " grants " + TicketAgent + " " + tccDatabase,
		"tart exec " + copyMakingName + " /usr/bin/sudo -n /bin/sh -c " + approvalScript + " approval " + TicketAgent + " " + DesktopUser,
		"tart exec -i " + copyMakingName + " /usr/bin/sudo -n /bin/sh -c " + programScript + " program " + DesktopUser + " " + jobsFolder,
		"tart exec -i " + copyMakingName + " /usr/bin/sudo -n /bin/sh -c " + guestAgentScript + " guest-agent " + guestAgentProgram + " " + GuestAgentVersion,
		"tart exec " + copyMakingName + " /usr/bin/sudo -n /bin/sh -c " + internetScript + " internet " + DesktopUser,
		"tart exec " + copyMakingName + " /bin/sync",
		"tart exec " + copyMakingName + " /usr/bin/sudo -n /sbin/shutdown -h now",
		"tart clone " + copyMakingName + " " + name,
		"tart delete " + copyMakingName,
	}
	at := 0
	for _, want := range inOrder {
		found := strings.Index(seen[at:], want)
		if found < 0 {
			t.Fatalf("missing, or out of order: %q in\n%s", want, seen)
		}
		at += found + len(want)
	}
	if _, err := os.Stat(filepath.Join(m.Dir, "job-vms", copyMakingName+".plist")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("the making's launchd job is left: %v", err)
	}
	copied := w.vm(name)
	if copied == nil || strings.Join(copied.recipe, " ") != "starter set-up desktop-user provision-desktop home administrator network grants grants approval program guest-agent internet vm-capabilities" ||
		copied.starter != "this agent's program" || copied.guestAgent != "tart-guest-agent "+GuestAgentVersion || copied.offline {
		t.Fatalf("the job copy: %+v", copied)
	}
	if w.vm(copyMakingName) != nil || m.copyMaking().Unfinished() {
		t.Fatal("the making's VM or note is left")
	}
	program := t.TempDir()
	if err := untar(copied.program, program); err != nil {
		t.Fatal(err)
	}
	if info, err := os.Stat(filepath.Join(program, "run.sh")); err != nil || info.Mode().Perm() != 0o755 {
		t.Fatalf("run.sh: %v", err)
	}
	if link, err := os.Readlink(filepath.Join(program, "bin", "run")); err != nil || link != "../run.sh" {
		t.Fatalf("link %q %v", link, err)
	}

	// Made once.
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	if err := m.Ready(context.Background()); err != nil || w.count("tart clone "+setUp) != 1 || w.count("tart clone "+name+" "+NamePrefix+"greet") != 1 {
		t.Fatalf("err = %v\n%s", err, w.seen())
	}
	if w.vm(setUp) == nil {
		t.Fatal("the set-up's copy went")
	}
}

// The making's VM runs behind the same fence as a job VM, and with no cache disk.
func TestTheJobCopysVMRunsFenced(t *testing.T) {
	w := newWorld(t).withoutJobCopy()
	m, _ := w.machine(oneSlot)
	if err := m.writeJob(copyMakingName, ""); err != nil {
		t.Fatal(err)
	}
	job, _ := os.ReadFile(m.jobPath(copyMakingName))
	want := append(append([]string{"/opt/homebrew/bin/tart", "run", "--no-graphics", "--no-audio"}, fenceFlags...), copyMakingName)
	if got := argumentsOf(t, string(job)); strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Fatalf("%q", got)
	}
	if err := m.writeJob(NamePrefix+"greet", "/a:b/greet.img"); err == nil || !strings.Contains(err.Error(), "colon") {
		t.Fatalf("err = %v", err)
	}
}

// Another set-up names another job copy: it is made, and the older one deleted.
func TestANewSetUpMakesANewJobCopyAndTheOlderGoes(t *testing.T) {
	w := newWorld(t)
	older := jobCopy()
	m, _ := w.machine(oneSlot)
	m.Image = "ghcr.io/cirruslabs/macos-tahoe-xcode@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	w.mu.Lock()
	w.vms[tart.CopyName(m.Image)] = &guest{state: "stopped", system: "darwin", runners: map[string]*guestRunner{}}
	w.mu.Unlock()
	if said := awaitReady(t, m); len(said) != 1 || said[0] != makingCopy {
		t.Fatalf("Ready said %q", said)
	}
	if w.vm(m.jobCopyName()) == nil || w.vm(older) != nil {
		t.Fatalf("\n%s", w.seen())
	}
}

// A making an earlier agent cut short is removed, the job copy its note says is not whole too, and made again.
func TestAHalfMadeJobCopyIsRemovedAndMadeAgain(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	name := jobCopy()
	w.mu.Lock()
	w.vms[copyMakingName] = &guest{state: "running", system: "darwin", runners: map[string]*guestRunner{}}
	w.mu.Unlock()
	if err := m.copyMaking().Begin(); err != nil {
		t.Fatal(err)
	}
	m.Recover(context.Background())
	seen := w.seen()
	if !strings.Contains(seen, "tart delete "+copyMakingName) || !strings.Contains(seen, "tart delete "+name) || w.vm(name) != nil || m.copyMaking().Unfinished() {
		t.Fatalf("\n%s", seen)
	}
	if said := awaitReady(t, m); len(said) != 1 || said[0] != makingCopy {
		t.Fatalf("Ready said %q", said)
	}
	if copied := w.vm(name); copied == nil || len(copied.recipe) != 14 {
		t.Fatalf("%+v", copied)
	}
}

// A making that fails leaves nothing, is said with its cause, and is tried again no sooner than CopyRetry.
func TestAFailedJobCopyIsSaidAndTriedAgainAfterTheWait(t *testing.T) {
	w := newWorld(t).withoutJobCopy()
	w.fail = []string{"tart exec " + copyMakingName + " /usr/bin/sudo -n /bin/sh -c " + administratorScript}
	m, logs := w.machine(oneSlot)
	now := time.Date(2026, 12, 22, 14, 0, 0, 0, time.UTC)
	m.Now = func() time.Time { return now }
	var said error
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(time.Millisecond) {
		said = m.Ready(context.Background())
		if said != nil && said.Error() != makingCopy {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("still %v", said)
		}
	}
	if !strings.HasPrefix(said.Error(), "This Mac could not make its job VM's copy, and tries again at 14:10: the desktop user could not be made an administrator") ||
		!strings.Contains(said.Error(), "it failed") || !strings.Contains(logs.String(), "could not be made") {
		t.Fatalf("Ready said %v", said)
	}
	if w.vm(copyMakingName) != nil || m.copyMaking().Unfinished() {
		t.Fatal("the failed making left its VM")
	}
	clones := w.count("tart clone")
	now = now.Add(9 * time.Minute)
	if err := m.Ready(context.Background()); err == nil || !strings.Contains(err.Error(), "could not make") || w.count("tart clone") != clones {
		t.Fatalf("tried again too soon: %v", err)
	}
	w.mu.Lock()
	w.fail = nil
	w.mu.Unlock()
	now = now.Add(2 * time.Minute)
	if said := awaitReady(t, m); len(said) != 1 || said[0] != makingCopy {
		t.Fatalf("Ready said %q", said)
	}
}

// With two macOS VMs running, the job copy waits: Ready says why, and nothing is cloned.
func TestTheJobCopyWaitsForAFreeVMSlot(t *testing.T) {
	w := newWorld(t).withoutJobCopy()
	w.vms["symphony-host"] = &guest{state: "running", system: "darwin"}
	m, _ := w.machine(oneSlot)
	if err := m.Ready(context.Background()); err == nil || err.Error() != twoMacOSVMs || w.count("tart clone") != 0 {
		t.Fatalf("err = %v\n%s", err, w.seen())
	}
	if err := m.MakeJobCopy(context.Background()); err == nil || err.Error() != twoMacOSVMs {
		t.Fatalf("err = %v", err)
	}
}

// A removal that leaves a process of its job spends the VM: the runner is forgotten all the same (its end was reported as it
// ended), no runner starts in the VM any more, and it goes once none of its runners is left, whatever Symphony keeps. A
// start for the repository meanwhile waits for that, then clones a fresh VM.
func TestARemovalThatLeavesAProcessSpendsTheJobVM(t *testing.T) {
	w := newWorld(t)
	m, logs := w.machine(Settings{Slots: 2})
	m.Keep([]string{"greet"}, time.Now())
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
	if _, there := listed(t, m, "rnr_1"); there || !strings.Contains(logs.String(), "processes that carry SYMPHONY_JOB=rnr_1 still run: 812") {
		t.Fatalf("the runner is still held, or the leftover not said:\n%s", logs.String())
	}
	if !strings.Contains(w.seen(), " remove 502 "+jobsFolder+" rnr_1 1") || w.vm(NamePrefix+"greet") == nil {
		t.Fatalf("\n%s", w.seen())
	}
	waiting := make(chan string, 1)
	m.waiting = func(what string) { waiting <- what }
	started := make(chan error, 1)
	go func() { started <- m.Start(bounded(t), start("rnr_3", "greet")) }()
	if what := awaitWaiting(t, waiting, started); !strings.Contains(what, "a removal left a process in") {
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
	if guest := w.vm(NamePrefix + "greet"); guest.runners["rnr_3"].slot != "1" {
		t.Fatalf("the fresh VM's slot %q", guest.runners["rnr_3"].slot)
	}
}

// A start waiting for a spent VM stops with its context, saying what it waited for.
func TestAStartWaitingForASpentJobVMStopsWithItsContext(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(Settings{Slots: 2})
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
	ctx, cancel := context.WithCancel(context.Background())
	m.waiting = func(string) { cancel() }
	if err := m.Start(ctx, start("rnr_3", "greet")); err == nil || !strings.Contains(err.Error(), "waited for the end of the job VM that takes no new runner (a removal left a process in it)") {
		t.Fatalf("err = %v", err)
	}
}

// At the agent's start, a job VM an earlier agent left that does not answer within RecoverWait is deleted, its runners
// ended with why, and the wait is bounded: with a look every 10 seconds and 30 seconds to answer, it is asked four times.
func TestAtTheStartASilentJobVMIsGivenItsWaitThenDeleted(t *testing.T) {
	w := newWorld(t)
	earlier, _ := w.machine(oneSlot)
	if err := earlier.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	probe := "tart exec " + NamePrefix + "greet /usr/bin/true"
	w.mu.Lock()
	w.fail = []string{probe}
	w.mu.Unlock()
	m, _ := w.machine(oneSlot)
	c := newClock(m)
	m.Dir, m.RecoverWait, m.Poll = earlier.Dir, 30*time.Second, 10*time.Second
	m.Sleep = c.pass
	asked := w.count(probe)
	m.Recover(context.Background())
	if w.count(probe)-asked != 4 || w.vm(NamePrefix+"greet") != nil {
		t.Fatalf("asked %d times\n%s", w.count(probe)-asked, w.seen())
	}
	found, _ := listed(t, m, "rnr_1")
	if found.Running || !strings.HasPrefix(found.Why, "Its job VM did not answer when the agent started again; it was deleted") {
		t.Fatalf("%+v", found)
	}
}

// The making proves, as the desktop user, that the job copy reaches github.com:443: a packet filter that outlived the
// network step fails the making, saying which user and why, and no job copy is kept.
func TestAJobCopyWhoseDesktopUserCannotReachGitHubIsNotKept(t *testing.T) {
	w := newWorld(t).withoutJobCopy()
	w.filterStays = true
	m, _ := w.machine(oneSlot)
	var said error
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(time.Millisecond) {
		said = m.Ready(context.Background())
		if said != nil && said.Error() != makingCopy {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("still %v", said)
		}
	}
	if !strings.Contains(said.Error(), "as "+DesktopUser+", the job copy's VM could not reach github.com on port 443") ||
		!strings.Contains(said.Error(), "Connection refused") {
		t.Fatalf("Ready said %v", said)
	}
	if w.vm(jobCopy()) != nil || w.vm(copyMakingName) != nil {
		t.Fatal("a job copy that cannot reach GitHub was kept")
	}
	if w.count("tart exec "+copyMakingName+" /usr/bin/sudo -n /bin/sh -c "+internetScript+" internet "+DesktopUser) != 1 {
		t.Fatalf("the proof did not run as the desktop user:\n%s", w.seen())
	}
}

// Without the pinned tart guest agent there is no job copy: the making fails before any VM is cloned.
func TestAJobCopyNeedsThePinnedGuestAgent(t *testing.T) {
	w := newWorld(t).withoutJobCopy()
	m, _ := w.machine(oneSlot)
	m.GuestAgent = func(context.Context) (string, error) {
		return "", errors.New("the tart guest agent 0.16.0's archive is not the pinned one: its SHA-256 is 00, not eb")
	}
	var said error
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(time.Millisecond) {
		said = m.Ready(context.Background())
		if said != nil && said.Error() != makingCopy {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("still %v", said)
		}
	}
	if !strings.Contains(said.Error(), "is not the pinned one") || w.count("tart clone") != 0 {
		t.Fatalf("Ready said %v after:\n%s", said, w.seen())
	}
}

// The recipe's version changes with the pinned guest agent and with the packet filter it takes away.
func TestTheRecipesVersionHoldsTheGuestAgentAndTheFilter(t *testing.T) {
	recipe := recipeVersion("starter")
	for _, part := range []string{GuestAgentVersion, GuestAgentArchiveDigest, guestAgentScript, networkScript, internetScript, desktopPfRules} {
		if !strings.Contains(recipeParts("starter"), part) {
			t.Fatalf("the recipe's version does not hold %q", part)
		}
	}
	if len(recipe) != 12 {
		t.Fatal(recipe)
	}
}

// A caller that read the Mac's VMs before a making kept its copy asks for the copy with that old reading: the copy that is
// there, whole, is neither made again nor taken away.
func TestAnOldReadingOfTheVMsMakesNoSecondJobCopy(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	name := jobCopy()
	before, err := m.localVMs(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	delete(before, name)
	if said := awaitReady(t, m); len(said) > 1 {
		t.Fatalf("Ready said %q", said)
	}
	if w.vm(name) == nil {
		t.Fatalf("no job copy:\n%s", w.seen())
	}
	clones := strings.Count(w.seen(), "tart clone "+copyMakingName+" "+name)
	if err := m.jobCopyReady(before); err == nil || err.Error() != makingCopy {
		t.Fatalf("with an old reading: %v", err)
	}
	if said := awaitReady(t, m); len(said) > 1 {
		t.Fatalf("Ready said %q after the old reading", said)
	}
	if w.vm(name) == nil || strings.Count(w.seen(), "tart clone "+copyMakingName+" "+name) != clones || strings.Contains(w.seen(), "tart delete "+name) {
		t.Fatalf("the job copy was made again or taken away:\n%s", w.seen())
	}
}
