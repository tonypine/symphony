//go:build !windows

package githubrunner

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/docker"
)

func TestAJobThatSharesTheMemoryIsMadeInTheRunsGroupAndSizedAgainAsOthersComeAndGo(t *testing.T) {
	containers, calls := fakeHost(t, dockerOK)
	ctx := context.Background()
	if err := containers.Start(ctx, Start{ID: "rnr_1", Repository: "web", MemoryMB: 9000, GuaranteedMB: 2048}); err != nil {
		t.Fatal(err)
	}
	if err := containers.GiveMemory(ctx, "rnr_1", sandbox.MemoryShare{GuaranteedMB: 2000, MostMB: 7000, SharedBy: 2}); err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		"--memory 9000m --memory-swap 9000m --memory-reservation 2048m --cgroup-parent symphonyruns.slice --oom-score-adj 500",
		"docker update --memory 7000m --memory-swap 7000m --memory-reservation 2000m symphony-github-rnr_1",
	} {
		if !strings.Contains(calls(), want) {
			t.Errorf("missing %q in\n%s", want, calls())
		}
	}
	// One with a fixed limit is in no group.
	fixed, calls := fakeHost(t, dockerOK)
	if err := fixed.Start(ctx, Start{ID: "rnr_1", Repository: "web", MemoryMB: 4096}); err != nil || strings.Contains(calls(), "--cgroup-parent") {
		t.Fatalf("err = %v, calls\n%s", err, calls())
	}
}

func TestAContainerOutsideTheRunsGroupHasMemoryOfItsOwn(t *testing.T) {
	for _, c := range []struct {
		docker string
		own    bool
		fails  bool
	}{
		{"echo symphonyruns.slice\n", false, false},
		{"echo\n", true, false},
		{"echo 'Error: No such container' >&2; exit 1\n", false, false},
		{"echo 'no Docker' >&2; exit 1\n", false, true},
	} {
		containers, _ := fakeHost(t, c.docker)
		if own, err := containers.HasOwnMemory(context.Background(), "rnr_1"); own != c.own || (err != nil) != c.fails {
			t.Errorf("%q: %v, err = %v", c.docker, own, err)
		}
	}
}

// putGroup writes what the system says of container's control group in the runs' own.
func putGroup(t *testing.T, containers *Containers, container, current, stat, events string) {
	t.Helper()
	folder := docker.ControlGroup(containers.ControlGroups, container)
	if err := os.MkdirAll(folder, 0o755); err != nil {
		t.Fatal(err)
	}
	for name, text := range map[string]string{"memory.current": current, "memory.stat": stat, "memory.events": events} {
		if err := os.WriteFile(filepath.Join(folder, name), []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
}

func TestWhatEachJobUsesIsReadFromItsGroup(t *testing.T) {
	containers, _ := fakeHost(t, "printf 'rnr_1 c1\\nrnr_2 c2\\n'\n")
	containers.ControlGroups = t.TempDir()
	// 3 GB, of which 1 GB are files the system can drop. The second is in no group of the runs'.
	putGroup(t, containers, "c1", "3221225472\n", "inactive_file 1073741824\n", "oom_kill 0\n")
	used, err := containers.UsedByRunnerMB(context.Background())
	if err != nil || !reflect.DeepEqual(used, map[string]int{"rnr_1": 2048}) {
		t.Fatalf("used %v, err = %v", used, err)
	}
	broken, _ := fakeHost(t, "exit 1\n")
	if _, err := broken.UsedByRunnerMB(context.Background()); err == nil {
		t.Fatal("no error")
	}
}

// inspected is a docker whose one runner, container c1, is as state says.
func inspected(state, limits string) string {
	return `case "$1 $2" in
"ps --all") echo c1 ;;
"container inspect") echo '[{"Id":"c1","Config":{"Labels":{"symphony.github-runner":"rnr_1"}},"State":` + state + `,"HostConfig":` + limits + `}]' ;;
esac
exit 0
`
}

func TestAProcessKilledForMemoryIsSaidWithWhatTheJobUsed(t *testing.T) {
	const shared = `{"Memory":9437184000,"MemoryReservation":2147483648}`
	const ended = `{"Status":"exited","ExitCode":0,"OOMKilled":false}`
	ctx := context.Background()
	containers, _ := fakeHost(t, inspected(`{"Status":"running"}`, shared))
	containers.ControlGroups = t.TempDir()
	putGroup(t, containers, "c1", "5463080960\n", "inactive_file 0\n", "low 0\noom_kill 0\n")
	if found, err := containers.List(ctx); err != nil || found[0].MemoryKill != nil {
		t.Fatalf("found %+v, err = %v", found, err)
	}
	containers.NoteUse()
	putGroup(t, containers, "c1", "1048576\n", "inactive_file 0\n", "low 0\noom_kill 2\n")
	containers.NoteUse()
	// The job ended by itself: its step failed, and the group went with the container.
	if err := os.RemoveAll(containers.ControlGroups); err != nil {
		t.Fatal(err)
	}
	containers.NoteUse()
	after, _ := fakeHost(t, inspected(ended, shared))
	after.memoryOf = containers.memoryOf
	found, err := after.List(ctx)
	want := &manifest.GitHubRunnerMemoryKill{Processes: 2, UsedMB: 5210, GuaranteedMB: 2048}
	if err != nil || !reflect.DeepEqual(found[0].MemoryKill, want) {
		t.Fatalf("found %+v, err = %v", found[0].MemoryKill, err)
	}
	if err := after.Remove(ctx, "rnr_1"); err != nil || len(after.memoryOf) != 0 {
		t.Fatalf("still known: %v, err = %v", after.memoryOf, err)
	}

	// One killed between the last look and the end is Docker's to say, and one with a limit of its own used all of it.
	fixed, _ := fakeHost(t, inspected(`{"Status":"exited","ExitCode":137,"OOMKilled":true}`, `{"Memory":4294967296}`))
	found, err = fixed.List(ctx)
	want = &manifest.GitHubRunnerMemoryKill{Processes: 1, UsedMB: 4096}
	if err != nil || !reflect.DeepEqual(found[0].MemoryKill, want) || found[0].Why != "The system ended it for memory." {
		t.Fatalf("found %+v %+v, err = %v", found[0], found[0].MemoryKill, err)
	}
	unharmed, _ := fakeHost(t, inspected(ended, shared))
	if found, err = unharmed.List(ctx); err != nil || found[0].MemoryKill != nil {
		t.Fatalf("found %+v, err = %v", found, err)
	}
}

// sharingMachine is a fakeMachine whose runners share the memory with the runs.
type sharingMachine struct {
	*fakeMachine
	given map[string]sandbox.MemoryShare
}

func (m sharingMachine) GiveMemory(_ context.Context, id string, memory sandbox.MemoryShare) error {
	m.given[id] = memory
	return nil
}
func (m sharingMachine) HasOwnMemory(context.Context, string) (bool, error) { return true, nil }
func (m sharingMachine) UsedByRunnerMB(context.Context) (map[string]int, error) {
	return map[string]int{"rnr_1": 5210}, nil
}

func TestAStartTakesItsShareOfTheMemoryAndHasAFixedLimitWithoutOne(t *testing.T) {
	for _, shares := range []bool{true, false} {
		runners, machine := newRunners()
		runners.ShareMemory = func(_ context.Context, id string) (sandbox.MemoryShare, bool) {
			return sandbox.MemoryShare{GuaranteedMB: 2048, MostMB: 9000, SharedBy: 1}, shares
		}
		if err := runners.Handle(context.Background(), command(StartType, "rnr_1", "web")); err != nil {
			t.Fatal(err)
		}
		awaited(t, runners)
		want := Start{ID: "rnr_1", Repository: "web", Configuration: "jit-rnr_1", MemoryMB: 4096, DiskGB: 30}
		if shares {
			want.MemoryMB, want.GuaranteedMB = 9000, 2048
		}
		if machine.started[0] != want {
			t.Errorf("started %+v, want %+v", machine.started[0], want)
		}
	}
}

func TestTheRunningRunnersAreListedOnceAndKnownFromThen(t *testing.T) {
	runners, machine := newRunners()
	ctx := context.Background()
	machine.put(Found{ID: "rnr_1", Running: true})
	machine.put(Found{ID: "rnr_2"})
	machine.list = errors.New("no Docker")
	if _, err := runners.ListRunning(ctx); err == nil {
		t.Fatal("no error")
	}
	machine.list = nil
	if running, err := runners.ListRunning(ctx); err != nil || !reflect.DeepEqual(running, []string{"rnr_1"}) {
		t.Fatalf("running %v, err = %v", running, err)
	}
	machine.list = errors.New("no Docker")
	if running, err := runners.ListRunning(ctx); err != nil || !reflect.DeepEqual(running, []string{"rnr_1"}) {
		t.Fatalf("running %v, err = %v", running, err)
	}
}

func TestARunnerEndedForMemoryIsReportedBrokenWithTheNumbers(t *testing.T) {
	runners, machine := newRunners()
	ctx := context.Background()
	if runners.SharesMemory() {
		t.Fatal("a machine that shares none is taken as sharing")
	}
	if runners.GiveMemory(ctx, "rnr_1", sandbox.MemoryShare{}) == nil {
		t.Fatal("given memory")
	}
	if _, err := runners.HasOwnMemory(ctx, "rnr_1"); err == nil {
		t.Fatal("no error")
	}
	if _, err := runners.UsedByRunnerMB(ctx); err == nil {
		t.Fatal("no error")
	}
	sharing := sharingMachine{fakeMachine: machine, given: map[string]sandbox.MemoryShare{}}
	runners.Machine = sharing
	memory := sandbox.MemoryShare{GuaranteedMB: 2048, MostMB: 9000, SharedBy: 1}
	if err := runners.GiveMemory(ctx, "rnr_1", memory); err != nil || sharing.given["rnr_1"] != memory || !runners.SharesMemory() {
		t.Fatalf("given %v, err = %v", sharing.given, err)
	}
	if own, err := runners.HasOwnMemory(ctx, "rnr_1"); err != nil || !own {
		t.Fatalf("own %v, err = %v", own, err)
	}
	if used, err := runners.UsedByRunnerMB(ctx); err != nil || used["rnr_1"] != 5210 {
		t.Fatalf("used %v, err = %v", used, err)
	}
	machine.put(Found{ID: "rnr_1", Running: true})
	runners.EndForMemory(ctx, "rnr_1", 5210, 2048)
	want := "The VM ran out of memory for its runs and GitHub jobs, and the job used the most above what is guaranteed to it: 5210 MB, of which 2048 MB are guaranteed."
	reported := runners.Reported(ctx)
	if len(reported) != 1 || !reported[0].Broke || !reported[0].TookJob || reported[0].Why != want {
		t.Fatalf("reported %+v", reported)
	}
	if _, left := machine.runners["rnr_1"]; left {
		t.Fatal("it still runs")
	}
}
