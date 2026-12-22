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

// localGuest runs, on this Mac and as the test's user, the script a `tart exec` would run in a job VM: the folders it
// works in are the test's.
type localGuest struct{}

func (localGuest) Run(ctx context.Context, stdin io.Reader, program string, args ...string) (string, error) {
	at := slices.Index(args, "/bin/sh")
	command := exec.CommandContext(ctx, "/bin/sh", args[at+1:]...)
	command.Stdin = stdin
	said, err := command.CombinedOutput()
	return string(said), err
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
	m := &Machine{Run: localGuest{}, Tart: "tart", runners: map[string]record{
		"rnr_1": {Repository: "greet", Slot: 1}, "rnr_2": {Repository: "greet", Slot: 2}, "rnr_3": {Repository: "greet", Slot: 3},
	}}
	m.AnswerWithin = 10 * time.Second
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

// A program that prints more than OutputLimit is stopped, and its error names it.
func TestAProgramThatPrintsWithoutEndIsStopped(t *testing.T) {
	said, err := Exec{}.Run(context.Background(), nil, "/bin/sh", "-c", "yes")
	if err == nil || err.Error() != "sh -c yes printed more than 1048576 bytes, and was stopped" || len(said) > OutputLimit {
		t.Fatalf("%d bytes, err = %v", len(said), err)
	}
	if said, err := (Exec{}).Run(context.Background(), nil, "/bin/echo", "fine"); err != nil || said != "fine\n" {
		t.Fatalf("%q %v", said, err)
	}
}
