package jobvm

import (
	"context"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

// These tests run the scripts a job VM is given with a real shell, on the machine that runs the tests: macOS or Linux
// (the host agent's tests run on Linux in CI). The scripts name their tools as a Mac has them; /bin/sh, /usr/bin/tail,
// /usr/bin/base64 and /usr/bin/grep are at those paths on both, and /bin/launchctl is only a Mac's: without it a runner
// reads as not running, which is what these tests give it.

// localGuest runs, on this machine and as the test's user, the script a `tart exec` would run in a job VM: the folders it
// works in are the test's. It goes through Exec, as the Mac's own commands do.
type localGuest struct{}

func (localGuest) Run(ctx context.Context, stdin io.Reader, program string, args ...string) (string, error) {
	at := slices.Index(args, "/bin/sh")
	return Exec{}.Run(ctx, stdin, "/bin/sh", args[at+1:]...)
}

// The listing, run by a real shell, reads only the runners the Mac names, sends the end of a long log only, tells from the
// whole log whether it took a job, and a status that is no number is none.
func TestTheListingReadsTheNamedRunnersAndTheEndOfTheirLogs(t *testing.T) {
	jobs := t.TempDir()
	write := func(path, text string) {
		t.Helper()
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write(filepath.Join(jobs, "runners", "rnr_1", "log"), "2026-12-18 20:37:50Z: Running job: build\n"+strings.Repeat("x", 4*printedBytes)+"\nthe end\n")
	write(filepath.Join(jobs, "runners", "rnr_1", "status"), "0\n")
	write(filepath.Join(jobs, "runners", "rnr_2", "status"), "$(touch pwned) 7")
	write(filepath.Join(jobs, "runners", "rnr_planted", "log"), "Running job: x\n")
	vm := &jobVM{name: NamePrefix + "greet", repository: "greet", uid: "99999"}
	m := &Machine{Run: localGuest{}, Tart: "tart", Dir: t.TempDir(), runners: map[string]record{
		"rnr_1": {Repository: "greet", Slot: 1}, "rnr_2": {Repository: "greet", Slot: 2}, "rnr_3": {Repository: "greet", Slot: 3},
	}}
	m.AnswerWithin = time.Minute
	inside, err := m.readRunnersIn(context.Background(), vm, jobs)
	if err != nil {
		t.Fatal(err)
	}
	if len(inside) != 2 || inside["rnr_planted"] != (inVM{}) {
		t.Fatalf("%+v", inside)
	}
	first := inside["rnr_1"]
	if first.running || !first.hasStatus || first.status != 0 || !first.tookJob || len(first.printed) != printedBytes || !strings.HasSuffix(first.printed, "the end\n") || first.printedErr != nil {
		t.Fatalf("rnr_1: running %t, status %t %d, took %t, %d bytes, %v", first.running, first.hasStatus, first.status, first.tookJob, len(first.printed), first.printedErr)
	}
	if second := inside["rnr_2"]; !second.hasStatus || second.status != 7 || second.tookJob {
		t.Fatalf("rnr_2: %+v", second)
	}
	if _, err := os.Stat("pwned"); err == nil {
		t.Fatal("a status was run")
	}
}

// The cache disk is given to the desktop user and kept out of Spotlight's index; a disk Spotlight indexes still is given
// all the same, and it is said.
func TestTheCacheDiskIsGivenToTheUserAndLeftOutOfSpotlight(t *testing.T) {
	for _, step := range []struct{ name, mdutil, said string }{
		{"turned off", "exit 0", ""},
		{"cannot be", "echo 'Error: unknown indexing state.'; exit 1", indexedStill + ": Error: unknown indexing state.\n"},
	} {
		t.Run(step.name, func(t *testing.T) {
			tools, disk := t.TempDir(), t.TempDir()
			asked := filepath.Join(tools, "asked")
			for name, script := range map[string]string{"chown": "", "mdutil": step.mdutil} {
				text := "#!/bin/sh\necho \"" + name + " $*\" >> '" + asked + "'\n" + script + "\n"
				if err := os.WriteFile(filepath.Join(tools, name), []byte(text), 0o755); err != nil {
					t.Fatal(err)
				}
			}
			t.Setenv("PATH", tools+":"+os.Getenv("PATH"))
			said, err := Exec{}.Run(context.Background(), nil, "/bin/sh", "-c", cacheScript, "cache", "desktop", disk)
			if err != nil || said != step.said {
				t.Fatalf("said %q, %v", said, err)
			}
			got, _ := os.ReadFile(asked)
			want := "chown desktop " + disk + "\nchown desktop " + disk + "/tools\nmdutil -i off " + disk + "\n"
			if string(got) != want {
				t.Fatalf("asked %q, want %q", got, want)
			}
			if _, err := os.Stat(filepath.Join(disk, "tools")); err != nil {
				t.Fatal(err)
			}
		})
	}
}

// At the agent's start, every folder of the runners' the Mac did not record goes from the VM, whatever its name.
func TestTheRunnersTheMacDidNotRecordAreRemoved(t *testing.T) {
	jobs := t.TempDir()
	for _, name := range []string{"rnr_1", "rnr_planted", ".hidden", "with space", "-rf"} {
		if err := os.MkdirAll(filepath.Join(jobs, "runners", name), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	if said, err := exec.Command("/bin/sh", "-c", unrecordedScript, "unrecorded", jobs, "rnr_1").CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, said)
	}
	left, _ := os.ReadDir(filepath.Join(jobs, "runners"))
	if len(left) != 1 || left[0].Name() != "rnr_1" {
		t.Fatalf("left %v", left)
	}
}

// A launch ends once launchd has started the runner's job: launchd holds a job back for some seconds after the desktop user's
// login, and the launch does not take one it holds for one that ran.
func TestALaunchEndsOnceLaunchdHasStartedTheJob(t *testing.T) {
	for _, test := range []struct{ name, launchctl, said, looks string }{
		{"held back, then running", `if [ "$looks" -lt 3 ]; then printf '\tstate = not running\n\truns = 0\n'; else printf '\tstate = running\n\truns = 1\n'; fi`, "", "3"},
		{"ran and ended", `printf '\tstate = not running\n\truns = 1\n'`, "", "1"},
		{"ran ten times", `printf '\tstate = not running\n\truns = 10\n'`, "", "1"},
		{"gone from launchd", `exit 113`, "launchd no longer has the runner's job.", "1"},
	} {
		t.Run(test.name, func(t *testing.T) {
			folder := t.TempDir()
			launchctl, count := filepath.Join(folder, "launchctl"), filepath.Join(folder, "looks")
			fake := "#!/bin/sh\n[ \"$*\" = 'print gui/502/job' ] || exit 64\necho look >> '" + count + "'\nlooks=$(grep -c look '" + count + "')\n" + test.launchctl + "\n"
			if err := os.WriteFile(launchctl, []byte(fake), 0o755); err != nil {
				t.Fatal(err)
			}
			said, err := exec.Command("/bin/sh", "-c", startedFunction+`started "$1" gui/502/job`, "started", launchctl).CombinedOutput()
			if (err != nil) != (test.said != "") || strings.TrimSpace(string(said)) != test.said {
				t.Fatalf("%v: %q", err, said)
			}
			if looks, _ := os.ReadFile(count); strings.Count(string(looks), "look") != int(test.looks[0]-'0') {
				t.Fatalf("looked %d times", strings.Count(string(looks), "look"))
			}
		})
	}
}

// What macOS asks over the screen and nobody answered is taken down before a job starts, unless another runner's job is
// there: one that ended is not.
func TestALaunchTakesDownWhatAnEarlierJobLeftMacOSAsking(t *testing.T) {
	for _, test := range []struct{ name, services, ended string }{
		{"no other job", "\t     410      - \tcom.apple.Finder\n", "-x -U 502 UserNotificationCenter\n"},
		{"an ended job", "\t       0      0 \t" + jobLabel + "rnr_1\n", "-x -U 502 UserNotificationCenter\n"},
		{"another job runs", "\t     813      - \t" + jobLabel + "rnr_1\n", ""},
	} {
		t.Run(test.name, func(t *testing.T) {
			folder := t.TempDir()
			launchctl, pkill, ended := filepath.Join(folder, "launchctl"), filepath.Join(folder, "pkill"), filepath.Join(folder, "ended")
			for path, script := range map[string]string{
				launchctl: "[ \"$*\" = 'print gui/502' ] || exit 64\nprintf '" + test.services + "'\n",
				// No question on the screen: the program that shows them does not run, and pkill fails.
				pkill: "echo \"$*\" > '" + ended + "'\nexit 1\n",
			} {
				if err := os.WriteFile(path, []byte("#!/bin/sh\n"+script), 0o755); err != nil {
					t.Fatal(err)
				}
			}
			if said, err := exec.Command("/bin/sh", "-c", questionsFunction+`set -eu; questions "$1" "$2" 502`, "questions", launchctl, pkill).CombinedOutput(); err != nil {
				t.Fatalf("%v: %s", err, said)
			}
			if got, _ := os.ReadFile(ended); string(got) != test.ended {
				t.Fatalf("ended %q, not %q", got, test.ended)
			}
		})
	}
}

// A runner's job, run by a real shell, reads and deletes its configuration, keeps its own files the user's alone, and gives the
// job the file mode GitHub's own runners give: a folder a job makes for another user is one that user can enter.
func TestAJobsFilesGetTheModeTheyGetOnGitHubsRunners(t *testing.T) {
	jobs := t.TempDir()
	runner := filepath.Join(jobs, "runners", "rnr_1")
	for _, folder := range []string{runner, filepath.Join(jobs, "slot-1"), filepath.Join(jobs, "program")} {
		if err := os.MkdirAll(folder, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	// Only a Mac's cp clones (-c).
	job := strings.Replace(jobScript, "cp -cR", "cp -R", 1)
	for path, text := range map[string]string{
		filepath.Join(runner, "configuration"):   "secret",
		filepath.Join(runner, "job.sh"):          job,
		filepath.Join(jobs, "program", "run.sh"): "#!/bin/sh\nmkdir made\nprintf %s \"$ACTIONS_RUNNER_INPUT_JITCONFIG\" > made/read\nexit 3\n",
	} {
		if err := os.WriteFile(path, []byte(text), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	command := exec.Command("/bin/sh", filepath.Join(runner, "job.sh"))
	command.Env = append(os.Environ(), "SYMPHONY_RUNNER_SLOT=1")
	if said, err := command.CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, said)
	}
	slot := filepath.Join(jobs, "slot-1")
	for path, mode := range map[string]os.FileMode{
		filepath.Join(slot, "runner", "made"): 0o755, filepath.Join(slot, "runner", "made", "read"): 0o644,
		filepath.Join(slot, ".tmp"): 0o700, filepath.Join(runner, "status"): 0o600,
	} {
		if info, err := os.Stat(path); err != nil || info.Mode().Perm() != mode {
			t.Errorf("%s: %v, %v, not %v", path, info, err, mode)
		}
	}
	read, _ := os.ReadFile(filepath.Join(slot, "runner", "made", "read"))
	status, _ := os.ReadFile(filepath.Join(runner, "status"))
	if string(read) != "secret" || strings.TrimSpace(string(status)) != "3" {
		t.Errorf("read %q, status %q", read, status)
	}
	if _, err := os.Stat(filepath.Join(runner, "configuration")); !os.IsNotExist(err) {
		t.Errorf("the configuration is still there: %v", err)
	}
}

// Two jobs of one VM that install the same tool at the same time each have a folder of their own for it, kept on the
// cache disk for the slot's next job, in the job VM after this one too.
func TestEachSlotInstallsItsToolsInItsOwnFolderOfTheCacheDisk(t *testing.T) {
	one, two, later := jobEnvironment("rnr_1", 1), jobEnvironment("rnr_2", 2), jobEnvironment("rnr_3", 1)
	for _, tools := range []string{"MISE_DATA_DIR", "RUNNER_TOOL_CACHE", "AGENT_TOOLSDIRECTORY", "SYMPHONY_BUILD_KEPT"} {
		if !strings.HasPrefix(one[tools], CacheVolume+"/") || one[tools] == two[tools] || one[tools] != later[tools] {
			t.Fatalf("%s: slot 1 %q, then %q; slot 2 %q", tools, one[tools], later[tools], two[tools])
		}
	}
	// What was built is the repository's: a slot takes the other's builds.
	if store := one["SYMPHONY_BUILD_STORE"]; !strings.HasPrefix(store, CacheVolume+"/") || store != two["SYMPHONY_BUILD_STORE"] {
		t.Fatalf("the builds: slot 1 %q, slot 2 %q", store, two["SYMPHONY_BUILD_STORE"])
	}
}
