package jobvm

import (
	"archive/tar"
	"compress/gzip"
	"context"
	"errors"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/githubrunner"
	"github.com/tonypine/symphony/host_agent/internal/tart"
)

var oneSlot = Settings{CPUs: 6, MemoryMB: 4096, Slots: 1, CacheGB: 1}

func start(id, repository string) githubrunner.Start {
	return githubrunner.Start{ID: id, Repository: repository, Configuration: secret, MemoryMB: 1, DiskGB: 1}
}

// listed is runner id as List says it stands.
func listed(t *testing.T, m *Machine, id string) (githubrunner.Found, bool) {
	t.Helper()
	found, err := m.List(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	for _, runner := range found {
		if runner.ID == id {
			return runner, true
		}
	}
	return githubrunner.Found{}, false
}

var programArguments = regexp.MustCompile(`(?s)<key>ProgramArguments</key>\s*<array>(.*?)</array>`)
var plistString = regexp.MustCompile(`<string>([^<]*)</string>`)

// argumentsOf are the program and arguments of the launchd job text.
func argumentsOf(t *testing.T, text string) []string {
	t.Helper()
	found := programArguments.FindStringSubmatch(text)
	if found == nil {
		t.Fatalf("no ProgramArguments in\n%s", text)
	}
	var arguments []string
	for _, value := range plistString.FindAllStringSubmatch(found[1], -1) {
		arguments = append(arguments, strings.ReplaceAll(value[1], "&amp;", "&"))
	}
	return arguments
}

// The first runner of a repository makes its job VM: the cache disk, formatted on the Mac, the clone of the job copy, its
// size, tart run behind softnet's fence with the cache disk, its desktop user at the desktop and its cache disk there,
// the fence checked once; then the runner's launchd job in the desktop session, in slot 1. Nothing is set in the VM: no
// login, no reboot, no program pushed.
func TestTheFirstStartMakesTheRepositorysJobVMBehindTheFenceWithItsCacheDisk(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	name := "symphony-job-greet"
	disk := filepath.Join(m.Dir, "job-caches", "greet.img")
	seen := w.seen()
	inOrder := []string{
		"hdiutil attach -nomount -imagekey diskimage-class=CRawDiskImage " + disk + ".partial",
		"diskutil eraseDisk APFS SymphonyCache GPT /dev/disk9",
		"hdiutil detach /dev/disk9",
		"tart clone " + jobCopy() + " " + name,
		"tart set " + name + " --cpu 6 --memory 4096",
		"launchctl bootstrap gui/501 " + filepath.Join(m.Dir, "job-vms", name+".plist"),
		"tart exec " + name + " /usr/bin/true",
		"tart exec " + name + " /usr/bin/sudo -n /bin/launchctl print gui/502",
		"tart exec " + name + " /bin/test -d " + CacheVolume,
		"tart exec " + name + " /bin/sh -c " + fenceScript + " fence ",
		" " + DesktopUser + "\n",
		"tart exec -i " + name + " /usr/bin/sudo -n /bin/sh -c " + launchScript + " launch " + DesktopUser + " 502 /Users/" + DesktopUser + "/symphony-jobs rnr_1 1 ",
	}
	at := 0
	for _, want := range inOrder {
		found := strings.Index(seen[at:], want)
		if found < 0 {
			t.Fatalf("missing, or out of order: %q in\n%s", want, seen)
		}
		at += found + len(want)
	}
	if w.count("tart exec "+name+" /bin/sh -c "+fenceScript) != 1 || w.count("launchctl bootstrap") != 1 || strings.Contains(seen, "desktop-user") ||
		strings.Contains(seen, " program ") || strings.Contains(seen, " starter ") {
		t.Fatalf("a job VM is set at its start:\n%s", seen)
	}
	if info, err := os.Stat(disk); err != nil || info.Size() != 1<<30 {
		t.Fatalf("the cache disk: %v", err)
	}
	if _, err := os.Stat(disk + ".partial"); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("the partial disk is left")
	}

	job, err := os.ReadFile(filepath.Join(m.Dir, "job-vms", name+".plist"))
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"/opt/homebrew/bin/tart", "run", "--no-graphics", "--no-audio", "--net-softnet", "--net-softnet-block=out @host",
		"--net-softnet-allow=out proto udp @host port 53,out proto tcp @host port 53,out proto udp @host port 67", "--disk", disk, name}
	if got := argumentsOf(t, string(job)); strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Fatalf("tart run is\n%q, not\n%q", got, want)
	}
	if !strings.Contains(string(job), "<key>PATH</key>\n\t\t<string>"+FenceFolder+":/usr/bin:/bin</string>") {
		t.Fatalf("tart's PATH does not start at the fence's folder:\n%s", job)
	}
	if strings.Contains(string(job), "KeepAlive</key>\n\t<true/>") {
		t.Fatal("a job VM is not kept alive")
	}

	runner := w.runner(name, "rnr_1")
	if runner == nil || runner.slot != "1" || runner.configuration != secret {
		t.Fatalf("the runner in the VM: %+v", runner)
	}
	for _, want := range []string{"<string>com.symphony.job.rnr_1</string>", "<key>LimitLoadToSessionType</key>\n\t<string>Aqua</string>",
		"<key>SYMPHONY_RUNNER_SLOT</key>\n\t\t<string>1</string>", "<key>SYMPHONY_BUILD_STORE</key>\n\t\t<string>/Volumes/SymphonyCache/builds</string>",
		"<key>SYMPHONY_BUILD_KEPT</key>\n\t\t<string>/Volumes/SymphonyCache/build-folders-slot-1</string>"} {
		if !strings.Contains(runner.job, want) {
			t.Fatalf("the runner's launchd job has no %q:\n%s", want, runner.job)
		}
	}
	if got := argumentsOf(t, runner.job); strings.Join(got, " ") != JobStarter+" /bin/sh /Users/symphony-desktop/symphony-jobs/runners/rnr_1/job.sh" {
		t.Fatalf("the runner's job runs %q", got)
	}
	if found, _ := listed(t, m, "rnr_1"); !found.Running {
		t.Fatalf("listed %+v", found)
	}

	for _, want := range []string{"<key>SYMPHONY_JOB</key>\n\t\t<string>rnr_1</string>"} {
		if !strings.Contains(runner.job, want) {
			t.Fatalf("the runner's launchd job has no %q:\n%s", want, runner.job)
		}
	}

	// A second runner of it, in the same VM: no clone, no second fence check.
	m.Settings = func() Settings { return Settings{Slots: 2} }
	if err := m.Start(context.Background(), start("rnr_2", "greet")); err != nil {
		t.Fatal(err)
	}
	if w.count("tart clone") != 1 || w.count("tart exec "+name+" /bin/sh -c "+fenceScript) != 1 {
		t.Fatalf("made again:\n%s", w.seen())
	}
	if runner := w.runner(name, "rnr_2"); runner == nil || runner.slot != "2" {
		t.Fatalf("the second runner: %+v", runner)
	}
}

// A job VM whose fence does not hold, or that cannot reach GitHub, is deleted and its start fails saying which.
func TestAJobVMWhoseFenceFailsIsDeletedAndTheStartSaysWhy(t *testing.T) {
	for _, fence := range []struct{ said, want string }{
		{"gateway 192.168.64.1\nroot mac reached\nuser mac blocked\nuser github reached\n", "The job VM reached this Mac at 192.168.64.1 port "},
		{"gateway 192.168.64.1\nroot mac blocked\nuser mac reached\nuser github reached\n", " as " + DesktopUser + ": its network fence does not hold."},
		{"gateway 192.168.64.1\nroot mac blocked\nuser mac blocked\nuser github blocked\n",
			"The job VM could not reach github.com on port 443 as " + DesktopUser + ", the user its jobs run as."},
		// A check that says nothing of a half is no proof of it.
		{"gateway 192.168.64.1\nuser mac blocked\nuser github reached\n", " as root: its network fence does not hold."},
		{"no gateway\n", "it has no default gateway"},
	} {
		w := newWorld(t)
		w.fence = fence.said
		m, _ := w.machine(oneSlot)
		err := m.Start(context.Background(), start("rnr_1", "greet"))
		if err == nil || !strings.Contains(err.Error(), fence.want) || !strings.Contains(err.Error(), "(the job VM was deleted)") {
			t.Fatalf("err = %v", err)
		}
		if w.vm("symphony-job-greet") != nil || !strings.Contains(w.seen(), "tart delete symphony-job-greet") {
			t.Fatalf("the VM is left:\n%s", w.seen())
		}
		if strings.Contains(w.seen(), " launch ") {
			t.Fatal("a runner started behind a fence that does not hold")
		}
		if _, err := os.Stat(filepath.Join(m.Dir, "job-vms", "symphony-job-greet.plist")); !errors.Is(err, os.ErrNotExist) {
			t.Fatal("its launchd job is left")
		}
		// Runners removes what a start that failed made: nothing is left.
		if err := m.Remove(context.Background(), "rnr_1"); err != nil {
			t.Fatal(err)
		}
		if found, err := m.List(context.Background()); err != nil || len(found) != 0 {
			t.Fatalf("listed %+v, %v", found, err)
		}
	}
}

func TestAStartPastTheSlotsOrForAnotherRepositoryIsRefused(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	err := m.Start(context.Background(), start("rnr_2", "greet"))
	if err == nil || err.Error() != "greet's job VM has no free slot: it runs 1 jobs at once." {
		t.Fatalf("err = %v", err)
	}
	err = m.Start(context.Background(), start("rnr_3", "other"))
	if err == nil || err.Error() != "greet's jobs hold this Mac's job VM." {
		t.Fatalf("err = %v", err)
	}
	if w.vm("symphony-job-other") != nil || w.count("tart clone") != 1 {
		t.Fatalf("another VM:\n%s", w.seen())
	}
	// What Runners does with a start that failed: its removal leaves greet's VM and runner as they are.
	for _, id := range []string{"rnr_2", "rnr_3"} {
		if err := m.Remove(context.Background(), id); err != nil {
			t.Fatal(err)
		}
	}
	if w.vm("symphony-job-greet") == nil || w.runner("symphony-job-greet", "rnr_1") == nil {
		t.Fatal("greet's VM went with another's removal")
	}
	if err := m.Start(context.Background(), start("rnr_4", "greet")); err == nil {
		t.Fatal("a refused start freed no slot")
	}
}

// The repository's last runner takes its VM with it, at once; the records go too.
func TestTheLastRemovalDeletesTheJobVM(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(Settings{Slots: 2, CacheGB: 1})
	for _, id := range []string{"rnr_1", "rnr_2"} {
		if err := m.Start(context.Background(), start(id, "greet")); err != nil {
			t.Fatal(err)
		}
	}
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if w.vm("symphony-job-greet") == nil || w.runner("symphony-job-greet", "rnr_1") != nil {
		t.Fatal("the first removal")
	}
	if err := m.Remove(context.Background(), "rnr_2"); err != nil {
		t.Fatal(err)
	}
	if w.vm("symphony-job-greet") != nil {
		t.Fatalf("the VM is left:\n%s", w.seen())
	}
	if entries, _ := os.ReadDir(filepath.Join(m.Dir, "job-vms", "runners")); len(entries) != 0 {
		t.Fatalf("records left: %v", entries)
	}
	if _, err := os.Stat(filepath.Join(m.Dir, "job-caches", "greet.img")); err != nil {
		t.Fatal("the cache disk outlives the VM")
	}
	// The next start makes the VM again, with the same cache disk.
	if err := m.Start(context.Background(), start("rnr_3", "greet")); err != nil {
		t.Fatal(err)
	}
	if w.count("tart clone") != 2 || w.count("hdiutil attach") != 1 {
		t.Fatalf("\n%s", w.seen())
	}
}

// A start that comes while the VM is deleted waits for the deletion, then clones again.
func TestAStartDuringTheDeletionWaitsAndClonesAgain(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	w.mu.Lock()
	w.deleting, w.release = make(chan string), make(chan struct{})
	w.mu.Unlock()
	removed := make(chan error, 1)
	go func() { removed <- m.Remove(context.Background(), "rnr_1") }()
	if deleted := <-w.deleting; deleted != "symphony-job-greet" {
		t.Fatalf("deleted %s", deleted)
	}
	waiting := make(chan string, 1)
	m.waiting = func(what string) { waiting <- what }
	started := make(chan error, 1)
	go func() { started <- m.Start(bounded(t), start("rnr_2", "greet")) }()
	// The start waits on the deletion: it cannot have cloned.
	if what := awaitWaiting(t, waiting, started); what != "the job VM's making or deletion" || w.count("tart clone") != 1 {
		t.Fatalf("waits for %q, after %d clones", what, w.count("tart clone"))
	}
	w.mu.Lock()
	w.deleting = nil
	w.mu.Unlock()
	close(w.release)
	if err := <-removed; err != nil {
		t.Fatal(err)
	}
	if err := <-started; err != nil {
		t.Fatal(err)
	}
	if w.count("tart clone") != 2 || w.runner("symphony-job-greet", "rnr_2") == nil {
		t.Fatalf("\n%s", w.seen())
	}
}

// The configuration is a secret: it reaches the VM on standard input, once, and is on no command line, in no launchd
// job and in no log.
func TestTheConfigurationIsOnNoCommandLineAndInNoLog(t *testing.T) {
	w := newWorld(t)
	m, logs := w.machine(Settings{Slots: 2, CacheGB: 1})
	_ = m.Start(context.Background(), start("rnr_1", "greet"))
	_ = m.Start(context.Background(), start("rnr_2", "greet"))
	w.end("symphony-job-greet", "rnr_1", "1", "Exiting with unknown error code\n")
	_, _ = m.List(context.Background())
	_ = m.Remove(context.Background(), "rnr_1")
	_ = m.Remove(context.Background(), "rnr_2")
	w.mu.Lock()
	defer w.mu.Unlock()
	given := 0
	for at, line := range w.lines {
		if strings.Contains(line, secret) {
			t.Fatalf("on a command line: %s", line)
		}
		if strings.Contains(w.stdins[at], secret) {
			given++
			if !strings.Contains(line, " launch ") {
				t.Fatalf("given to %s", line)
			}
		}
	}
	if given != 2 || strings.Contains(logs.String(), secret) {
		t.Fatalf("given %d times; logs %q", given, logs.String())
	}
	_ = filepath.WalkDir(m.Dir, func(path string, entry fs.DirEntry, err error) error {
		if err == nil && !entry.IsDir() && !strings.HasSuffix(path, ".img") {
			if data, _ := os.ReadFile(path); strings.Contains(string(data), secret) {
				t.Errorf("in %s", path)
			}
		}
		return nil
	})
}

// List says how a runner stands from its VM: running, then ended with its status, whether it took a job and what it
// printed.
func TestListSaysHowEachRunnerStands(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(Settings{Slots: 3, CacheGB: 1})
	for _, id := range []string{"rnr_1", "rnr_2", "rnr_3"} {
		if err := m.Start(context.Background(), start(id, "greet")); err != nil {
			t.Fatal(err)
		}
	}
	w.end("symphony-job-greet", "rnr_1", "0", "√ Connected to GitHub\n2026-12-18 20:37:50Z: Running job: build\n2026-12-18 20:39:50Z: Job build completed with result: Succeeded\n")
	w.end("symphony-job-greet", "rnr_2", "2", "boom\n")
	w.mu.Lock()
	w.vms["symphony-job-greet"].runners["rnr_3"].running = false
	w.mu.Unlock()
	if found, _ := listed(t, m, "rnr_1"); found.Running || found.Status != 0 || !found.TookJob || !strings.Contains(found.Output, "Succeeded") || found.Why != "" {
		t.Fatalf("rnr_1 %+v", found)
	}
	if found, _ := listed(t, m, "rnr_2"); found.Running || found.Status != 2 || found.Why != "Its program ended with status 2." || found.Output != "boom\n" {
		t.Fatalf("rnr_2 %+v", found)
	}
	if found, _ := listed(t, m, "rnr_3"); found.Running || found.Status != 137 || !strings.Contains(found.Why, "ended without saying how") {
		t.Fatalf("rnr_3 %+v", found)
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if err := m.AwaitEnd(ctx, "rnr_1"); err != nil {
		t.Fatal(err)
	}
}

// List reads the job VM once per call, whatever its runners, and a reading stands for ListFor: a burst of Lists (a
// report, AwaitEnd, a command) shares one. A start or a removal is seen at the next List.
func TestListReadsTheJobVMOnceAndABurstSharesIt(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(Settings{Slots: 3, CacheGB: 1})
	m.ListFor = time.Hour
	for _, id := range []string{"rnr_1", "rnr_2"} {
		if err := m.Start(context.Background(), start(id, "greet")); err != nil {
			t.Fatal(err)
		}
	}
	w.end("symphony-job-greet", "rnr_1", "0", "√ Connected to GitHub\n2026-12-18 20:37:50Z: Running job: build\n")
	reads := func() int { return w.count("tart exec symphony-job-greet /usr/bin/sudo -n /bin/sh -c " + listScript) }
	execs := func() int {
		return w.count("tart exec symphony-job-greet ") + w.count("tart exec -i symphony-job-greet ")
	}
	before, execsBefore := reads(), execs()
	for range 5 {
		found, err := m.List(context.Background())
		if err != nil || len(found) != 2 {
			t.Fatalf("listed %+v, %v", found, err)
		}
	}
	if reads()-before != 1 || execs()-execsBefore != 1 {
		t.Fatalf("%d readings, %d execs for 5 Lists:\n%s", reads()-before, execs()-execsBefore, w.seen())
	}
	if found, _ := listed(t, m, "rnr_1"); !found.TookJob || found.Running {
		t.Fatalf("rnr_1 %+v", found)
	}
	if err := m.Start(context.Background(), start("rnr_3", "greet")); err != nil {
		t.Fatal(err)
	}
	if _, there := listed(t, m, "rnr_3"); !there || reads()-before != 2 {
		t.Fatalf("the start was not seen at the next List (%d readings)", reads()-before)
	}
	if err := m.Remove(context.Background(), "rnr_3"); err != nil {
		t.Fatal(err)
	}
	if _, there := listed(t, m, "rnr_3"); there || reads()-before != 3 {
		t.Fatalf("the removal was not seen at the next List (%d readings)", reads()-before)
	}
}

// A job VM that stopped by itself is deleted at the next look, and its runners are ended with why.
func TestAJobVMThatStoppedEndsItsRunners(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	w.mu.Lock()
	w.vms["symphony-job-greet"].state = "stopped"
	w.mu.Unlock()
	found, _ := listed(t, m, "rnr_1")
	if found.Running || found.Status != 137 || !strings.HasPrefix(found.Why, "Its job VM stopped while it ran") {
		t.Fatalf("%+v", found)
	}
	if w.vm("symphony-job-greet") != nil {
		t.Fatal("the VM is left")
	}
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if _, there := listed(t, m, "rnr_1"); there {
		t.Fatal("still listed")
	}
}

// At the agent's start, a job VM an earlier agent left, which the Mac's own record says passed its checks, is taken on with
// the runners the Mac recorded in it, their slots known; one with no runner left goes as Symphony says (here: with its last
// runner); one that stopped is deleted, its runners ended with why.
func TestTheStartFindsWhatAnEarlierAgentLeft(t *testing.T) {
	w := newWorld(t)
	earlier, _ := w.machine(oneSlot)
	if err := earlier.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	m, _ := w.machine(oneSlot)
	m.Dir = earlier.Dir
	found, there := listed(t, m, "rnr_1")
	if !there || !found.Running {
		t.Fatalf("%+v", found)
	}
	if err := m.Start(context.Background(), start("rnr_2", "greet")); err == nil || !strings.Contains(err.Error(), "no free slot") {
		t.Fatalf("its slot is not known: %v", err)
	}
	if err := m.Remove(context.Background(), "rnr_2"); err != nil {
		t.Fatal(err)
	}
	if w.count("tart clone") != 1 {
		t.Fatal("cloned again")
	}

	// One with no runner left.
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if w.vm("symphony-job-greet") != nil {
		t.Fatal("an empty job VM is left")
	}

	// One that stopped, with a runner the Mac kept.
	stopped, _ := w.machine(oneSlot)
	if err := stopped.Start(context.Background(), start("rnr_5", "other")); err != nil {
		t.Fatal(err)
	}
	w.mu.Lock()
	w.vms["symphony-job-other"].state = "stopped"
	w.mu.Unlock()
	after, _ := w.machine(oneSlot)
	after.Dir = stopped.Dir
	found, _ = listed(t, after, "rnr_5")
	if found.Running || found.Status != 137 || !strings.Contains(found.Why, "had stopped when the agent started again") {
		t.Fatalf("%+v", found)
	}
	if w.vm("symphony-job-other") != nil {
		t.Fatal("the stopped VM is left")
	}
}

// A job is an administrator in its VM: a runner's folder it made there, which the Mac never recorded, is never taken on at
// the agent's start; it is removed. A runner the Mac recorded and whose record went is not taken on either: what the VM
// says of its runners is no record.
func TestAtTheStartOnlyTheRunnersTheMacRecordedAreTakenOn(t *testing.T) {
	w := newWorld(t)
	earlier, _ := w.machine(Settings{Slots: 3})
	for _, id := range []string{"rnr_1", "rnr_2"} {
		if err := earlier.Start(context.Background(), start(id, "greet")); err != nil {
			t.Fatal(err)
		}
	}
	w.mu.Lock()
	w.vms[NamePrefix+"greet"].runners["rnr_planted"] = &guestRunner{slot: "3", running: true, log: "Running job: x\n"}
	w.mu.Unlock()
	if err := os.Remove(filepath.Join(earlier.Dir, "job-vms", "runners", "rnr_2.json")); err != nil {
		t.Fatal(err)
	}
	m, _ := w.machine(Settings{Slots: 3})
	m.Dir = earlier.Dir
	found, err := m.List(context.Background())
	if err != nil || len(found) != 1 || found[0].ID != "rnr_1" || !found[0].Running {
		t.Fatalf("listed %+v, %v", found, err)
	}
	if w.runner(NamePrefix+"greet", "rnr_planted") != nil || w.runner(NamePrefix+"greet", "rnr_2") != nil {
		t.Fatal("a runner's folder the Mac does not hold a record of is left in the VM")
	}
	if !strings.Contains(w.seen(), " unrecorded "+jobsFolder+" rnr_1\n") {
		t.Fatalf("\n%s", w.seen())
	}
}

// At the agent's start, a job VM without the Mac's own record that it passed its checks (the fence's among them) is
// deleted, as is one whose record says it never did, says nothing the agent knows, or is another repository's: it may
// never have been checked. Its runners are ended with why.
func TestAtTheStartAJobVMWithoutTheMacsReadyRecordIsDeleted(t *testing.T) {
	for _, record := range []string{"", `{"repository":"greet","state":"making","copy":"` + jobCopy() + `"}`, `{"repository":"other","state":"ready","copy":"` + jobCopy() + `"}`,
		`{"repository":"greet","ready":true}`, `{"repository":"greet","state":"rea`} {
		w := newWorld(t)
		earlier, _ := w.machine(oneSlot)
		if err := earlier.Start(context.Background(), start("rnr_1", "greet")); err != nil {
			t.Fatal(err)
		}
		path := filepath.Join(earlier.Dir, "job-vms", NamePrefix+"greet.json")
		if kept, err := os.ReadFile(path); err != nil || !strings.HasPrefix(string(kept), `{"repository":"greet","state":"ready","copy":"`+jobCopy()+`","runners":["rnr_1"],"made_at":"`) {
			t.Fatalf("the Mac's record of its job VM: %s %v", kept, err)
		}
		if err := os.Remove(path); err != nil {
			t.Fatal(err)
		}
		if record != "" {
			if err := os.WriteFile(path, []byte(record), 0o600); err != nil {
				t.Fatal(err)
			}
		}
		m, _ := w.machine(oneSlot)
		m.Dir = earlier.Dir
		found, _ := listed(t, m, "rnr_1")
		if found.Running || !strings.Contains(found.Why, "had not passed its checks when the agent started again") {
			t.Fatalf("record %q: %+v", record, found)
		}
		if w.vm(NamePrefix+"greet") != nil {
			t.Fatalf("record %q: the job VM is left", record)
		}
		if _, err := os.Stat(path); !os.IsNotExist(err) {
			t.Fatalf("record %q: its record is left", record)
		}
	}
}

func TestReadySaysWhatTheMacLacks(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	if err := m.Ready(context.Background()); err != nil {
		t.Fatal(err)
	}
	m.RootSetUID = func(fs.FileInfo) bool { return false }
	if said := awaitFence(t, m); said[len(said)-1] != "This Mac has no network fence for job VMs yet: install it from Settings › Infrastructure." {
		t.Fatalf("said %q", said)
	}
	m.Stat = func(path string) (fs.FileInfo, error) {
		if strings.HasSuffix(path, "softnet") {
			return nil, os.ErrNotExist
		}
		return os.Stat(os.Args[0])
	}
	if err := m.Ready(context.Background()); err == nil || !strings.Contains(err.Error(), "no network fence") {
		t.Fatalf("err = %v", err)
	}
	m.RootSetUID = func(fs.FileInfo) bool { return true }
	m.Stat = func(string) (fs.FileInfo, error) { return os.Stat(os.Args[0]) }
	// Two macOS VMs run beside: no VM can start. A Linux VM does not count.
	w.mu.Lock()
	w.vms["symphony-host"] = &guest{state: "running", system: "darwin"}
	w.vms["linux-host"] = &guest{state: "running", system: "linux"}
	w.mu.Unlock()
	if err := m.Ready(context.Background()); err == nil || err.Error() != "This Mac already runs two macOS VMs." {
		t.Fatalf("err = %v", err)
	}
	// With a job VM a runner can start in, a start needs no other VM: Ready is nil, whatever else runs.
	w.mu.Lock()
	w.vms["symphony-host"].state = "stopped"
	w.mu.Unlock()
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	w.mu.Lock()
	w.vms["symphony-host"].state = "running"
	w.mu.Unlock()
	if err := m.Ready(context.Background()); err != nil {
		t.Fatalf("with its job VM there: %v", err)
	}
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	w.mu.Lock()
	w.vms["symphony-host"].state = "stopped"
	delete(w.vms, tart.CopyName(image))
	w.mu.Unlock()
	if err := m.Ready(context.Background()); err == nil || err.Error() != "This Mac has no set-up copy of a VM yet." {
		t.Fatalf("err = %v", err)
	}
	m.Stat = func(string) (fs.FileInfo, error) { return nil, os.ErrNotExist }
	if err := m.Ready(context.Background()); err == nil || !strings.Contains(err.Error(), "no tart") {
		t.Fatalf("err = %v", err)
	}
}

func TestSettingsTakeDefaultsAndKeepTheSlotsInRange(t *testing.T) {
	for _, given := range []struct{ in, want Settings }{
		{Settings{}, DefaultSettings},
		{Settings{CPUs: 4, MemoryMB: 8192, Slots: 9, CacheGB: 120}, Settings{CPUs: 4, MemoryMB: 8192, Slots: 4, CacheGB: 120}},
		{Settings{Slots: -1}, DefaultSettings},
	} {
		if got := given.in.normal(); got != given.want {
			t.Fatalf("%+v: %+v", given.in, got)
		}
	}
}

// untar unpacks the gzipped tarball into folder.
func untar(tarball, folder string) error {
	zipped, err := gzip.NewReader(strings.NewReader(tarball))
	if err != nil {
		return err
	}
	archive := tar.NewReader(zipped)
	for {
		header, err := archive.Next()
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
		path := filepath.Join(folder, header.Name)
		switch header.Typeflag {
		case tar.TypeDir:
			err = os.MkdirAll(path, header.FileInfo().Mode().Perm())
		case tar.TypeSymlink:
			err = os.Symlink(header.Linkname, path)
		case tar.TypeReg:
			var data []byte
			if data, err = io.ReadAll(archive); err == nil {
				err = os.WriteFile(path, data, header.FileInfo().Mode().Perm())
			}
		}
		if err != nil {
			return err
		}
	}
}

// A cache disk that could not be made leaves nothing behind, and no VM is cloned.
func TestACacheDiskThatCouldNotBeMadeLeavesNothing(t *testing.T) {
	w := newWorld(t)
	w.fail = []string{"diskutil eraseDisk"}
	m, _ := w.machine(oneSlot)
	err := m.Start(context.Background(), start("rnr_1", "greet"))
	if err == nil || !strings.HasPrefix(err.Error(), "The cache disk of greet could not be made: ") {
		t.Fatalf("err = %v", err)
	}
	if entries, _ := os.ReadDir(filepath.Join(m.Dir, "job-caches")); len(entries) != 0 || w.count("hdiutil detach /dev/disk9") != 1 || w.count("tart clone") != 0 {
		t.Fatalf("left %v\n%s", entries, w.seen())
	}
}

// A VM whose guest never answers is deleted, and its start says so with what tart said.
func TestAJobVMWhoseGuestNeverAnswersIsDeleted(t *testing.T) {
	w := newWorld(t)
	w.fail = []string{"tart exec symphony-job-greet /usr/bin/true"}
	m, _ := w.machine(oneSlot)
	m.GuestWait = 10 * time.Millisecond
	if err := os.MkdirAll(filepath.Join(m.Dir, "job-vms"), 0o700); err != nil {
		t.Fatal(err)
	}
	// tart writes its log as the VM runs.
	m.Run = logging{w, filepath.Join(m.Dir, "job-vms", "symphony-job-greet.log")}
	err := m.Start(context.Background(), start("rnr_1", "greet"))
	if err == nil || !strings.Contains(err.Error(), "The job VM's guest did not answer within") || !strings.Contains(err.Error(), "tart run said: softnet: permission denied") ||
		!strings.Contains(err.Error(), "(the job VM was deleted)") || w.vm("symphony-job-greet") != nil {
		t.Fatalf("err = %v", err)
	}
}

// AwaitEnd returns once the runner no longer runs.
func TestAwaitEndReturnsOnceTheRunnerEnded(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	polls := make(chan struct{}, 100)
	m.Sleep = func(time.Duration) { polls <- struct{}{}; time.Sleep(time.Millisecond) }
	ended := make(chan error, 1)
	go func() { ended <- m.AwaitEnd(context.Background(), "rnr_1") }()
	// It polls only after it found the runner running, twice here.
	<-polls
	<-polls
	select {
	case err := <-ended:
		t.Fatalf("returned while it runs: %v", err)
	default:
	}
	w.end("symphony-job-greet", "rnr_1", "0", "")
	if err := <-ended; err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	w.mu.Lock()
	w.vms["symphony-job-greet"].runners["rnr_1"].running = true
	w.mu.Unlock()
	if err := m.AwaitEnd(ctx, "rnr_1"); !errors.Is(err, context.Canceled) {
		t.Fatalf("err = %v", err)
	}
}

func TestExecSaysWhatAFailedProgramPrinted(t *testing.T) {
	said, err := Exec{}.Run(context.Background(), strings.NewReader("in"), "/bin/sh", "-c", "cat; echo boom >&2; exit 3", "not this")
	if err == nil || !strings.Contains(err.Error(), "sh -c cat; echo boom >&2; exit 3: exit status 3: inboom") || strings.Contains(err.Error(), "not this") || said != "inboom\n" {
		t.Fatalf("said %q, err = %v", said, err)
	}
	if said, err := (Exec{}).Run(context.Background(), nil, "/bin/echo", "ok"); err != nil || said != "ok\n" {
		t.Fatalf("said %q, err = %v", said, err)
	}
}

func TestOnlyARootSetUIDFileIsTheFence(t *testing.T) {
	file := filepath.Join(t.TempDir(), "softnet")
	if err := os.WriteFile(file, nil, 0o755); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(file)
	if err != nil {
		t.Fatal(err)
	}
	if rootSetUID(info) {
		t.Fatal("a file of the test's user is no fence")
	}
}

// logging is w where a VM's start has tart say that it cannot run softnet, in log.
type logging struct {
	*world
	log string
}

func (l logging) Run(ctx context.Context, stdin io.Reader, program string, args ...string) (string, error) {
	if len(args) > 0 && args[0] == "bootstrap" {
		if err := os.WriteFile(l.log, []byte("softnet: permission denied\n"), 0o600); err != nil {
			return "", err
		}
	}
	return l.world.Run(ctx, stdin, program, args...)
}
