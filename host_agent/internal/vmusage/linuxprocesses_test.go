package vmusage

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// linuxHost is a /proc and a cgroup tree in a test's folder.
type linuxHost struct {
	t             *testing.T
	proc, cgroups string
}

func newLinuxHost(t *testing.T) *linuxHost {
	return &linuxHost{t: t, proc: t.TempDir(), cgroups: t.TempDir()}
}

func (l *linuxHost) write(path, text string) {
	l.t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		l.t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
		l.t.Fatal(err)
	}
}

// process has pid run in unit, having used ticks, with ownPages of its own memory and 10 shared.
func (l *linuxHost) process(pid int, name, unit string, ticks, ownPages int) {
	folder := filepath.Join(l.proc, fmt.Sprint(pid))
	l.write(filepath.Join(folder, "stat"), fmt.Sprintf("%d (%s) S 1 1 1 0 -1 0 0 0 0 0 %d 0 0 0 20 0 1 0 77 0 0", pid, name, ticks))
	l.write(filepath.Join(folder, "statm"), fmt.Sprintf("9999 %d 10 0 0 0 0", ownPages+10))
	l.write(filepath.Join(folder, "cgroup"), "0::"+unit+"\n")
}

func (l *linuxHost) unit(unit string, seconds float64, currentMB, cacheMB int) {
	l.write(filepath.Join(l.cgroups, unit, "cpu.stat"), fmt.Sprintf("usage_usec %d\nuser_usec 1\n", int(seconds*1e6)))
	l.write(filepath.Join(l.cgroups, unit, "memory.current"), fmt.Sprintln(currentMB<<20))
	l.write(filepath.Join(l.cgroups, unit, "memory.stat"), fmt.Sprintf("anon 1\nfile %d\nshmem 0\n", cacheMB<<20))
}

func TestALinuxHostsUseIsToldByItsUnits(t *testing.T) {
	host := newLinuxHost(t)
	reader := linuxProcesses{proc: host.proc, cgroups: host.cgroups, pageBytes: 1 << 20}
	const container, updater = "/system.slice/docker-0a1b.scope", "/system.slice/unattended-upgrades.service"
	at := func(scale int) {
		// The container's cgroup holds what its ended processes used, and its processes are in one of its own.
		host.process(10, "node", container+"/init.scope", 100*scale, 200)
		host.unit(container, 10*float64(scale), 600, 100)
		host.process(20, "symphony-agent", "/system.slice/symphony-agent.service", 5*scale, 30)
		host.unit("/system.slice/symphony-agent.service", 0.05*float64(scale), 40, 10)
		host.process(30, "apt (get)", updater, 500*scale, 50)
		host.unit(updater, 7.5*float64(scale), 80, 0)
		host.process(40, "kworker/0:1", "/", 50*scale, 0)
	}
	at(1)
	host.write(filepath.Join(host.proc, "meminfo"), "")
	host.write(filepath.Join(host.proc, "77", "stat"), "77 (ended")
	now := time.Now()
	if _, ok := reader.read(now); ok {
		t.Fatal("the first reading says what was used since nothing")
	}
	at(2)
	reading, ok := reader.read(now.Add(5 * time.Second))
	if !ok || reading.Work != (manifest.Use{CPUCores: 2, MemoryMB: 500}) || reading.Serving != (manifest.Use{CPUCores: 0.01, MemoryMB: 30}) || reading.Other != (manifest.Use{CPUCores: 1.6, MemoryMB: 50}) {
		t.Fatalf("reading %+v, %t", reading, ok)
	}
	want := []manifest.ProcessUse{
		{Name: "apt (get)", Use: manifest.Use{CPUCores: 1, MemoryMB: 50}},
		{Name: "unattended-upgrades.service", Use: manifest.Use{CPUCores: 0.5}},
		{Name: "kworker/0:1", Use: manifest.Use{CPUCores: 0.1}},
	}
	if fmt.Sprint(reading.OtherMost) != fmt.Sprint(want) {
		t.Fatalf("most %+v", reading.OtherMost)
	}
	// A unit started again counts from zero, and one with no cgroup of its own is read by its processes.
	host.unit(container, 5, 600, 100)
	if err := os.RemoveAll(filepath.Join(host.cgroups, container, "memory.stat")); err != nil {
		t.Fatal(err)
	}
	if reading, _ = reader.read(now.Add(10 * time.Second)); reading.Work != (manifest.Use{CPUCores: 1, MemoryMB: 200}) {
		t.Fatalf("reading %+v", reading)
	}
}

func TestTheUnitOfAProcess(t *testing.T) {
	for cgroup, want := range map[string]string{
		"0::/\n":                                        "/",
		"0::/system.slice/docker-0a1b.scope\n":          "/system.slice/docker-0a1b.scope",
		"0::/docker/0a1b/init\n":                        "/docker/0a1b",
		"0::/user.slice/user-0.slice/session-1.scope\n": "/user.slice/user-0.slice/session-1.scope",
		"0::/init.scope":                                "/init.scope",
		"0::/kubepods/besteffort":                       "/kubepods/besteffort",
	} {
		if got := unitOf(cgroup); got != want {
			t.Errorf("%q is %s's, not %s's", cgroup, got, want)
		}
	}
	for unit, want := range map[string]owner{"/docker/0a1b": work, "/system.slice/docker-0a1b.scope": work, "/system.slice/docker.service": serving, "/system.slice/containerd.service": serving, "/system.slice/docker.socket": other} {
		if got := containerOf(unit); want == work && got != "0a1b" {
			t.Errorf("%s is container %s", unit, got)
		}
		if got := ownerOfUnit(unit); got != want {
			t.Errorf("%s is %d, not %d", unit, got, want)
		}
	}
}

// A host with a run and its database, two GitHub jobs, a site and a sandbox kept with no run: each item's use is read from
// the cgroups Work is, one that starts between two readings from its start, and one that ended is in no reading more.
func TestALinuxHostsWorkIsToldApartByItsRunsAndGitHubJobs(t *testing.T) {
	host := newLinuxHost(t)
	known := true
	var asked []string
	reader := linuxProcesses{proc: host.proc, cgroups: host.cgroups, pageBytes: 1 << 20, itemsOf: func(containers []string) (map[string]manifest.WorkItem, bool) {
		asked = containers
		run, one, two := manifest.WorkItem{ID: "run-1", Kind: manifest.WorkItemRun}, manifest.WorkItem{ID: "rnr_1", Kind: manifest.WorkItemGitHubJob}, manifest.WorkItem{ID: "rnr_2", Kind: manifest.WorkItemGitHubJob}
		whose := map[string]manifest.WorkItem{"5b0c": run, "db01": run, "9a01": one, "9a02": two}
		items := map[string]manifest.WorkItem{}
		for _, container := range containers {
			if item, is := whose[container]; is {
				items[container] = item
			}
		}
		return items, known
	}}
	unit := func(container string) string { return "/system.slice/docker-" + container + ".scope" }
	pids := map[string]int{"5b0c": 10, "db01": 11, "9a01": 12, "9a02": 13, "517e": 14, "4e97": 15}
	uses := func(container string, seconds float64, memoryMB int) {
		host.process(pids[container], "main", unit(container), 1, 1)
		host.unit(unit(container), seconds, memoryMB, 0)
	}
	uses("5b0c", 10, 900)
	uses("db01", 1, 100)
	uses("9a01", 20, 2000)
	uses("517e", 5, 300)
	uses("4e97", 0, 40)
	now := time.Now()
	if _, ok := reader.read(now); ok || asked != nil {
		t.Fatal("the first reading says what was used since nothing")
	}
	uses("5b0c", 15, 1000)
	uses("db01", 2, 110)
	uses("9a01", 25, 2500)
	uses("9a02", 2.5, 400)
	uses("517e", 6, 300)
	reading, _ := reader.read(now.Add(5 * time.Second))
	want := []manifest.WorkItemUse{
		{WorkItem: manifest.WorkItem{ID: "rnr_1", Kind: "github_job"}, Use: manifest.Use{CPUCores: 1, MemoryMB: 2500}},
		{WorkItem: manifest.WorkItem{ID: "rnr_2", Kind: "github_job"}, Use: manifest.Use{CPUCores: 0.5, MemoryMB: 400}},
		{WorkItem: manifest.WorkItem{ID: "run-1", Kind: "run"}, Use: manifest.Use{CPUCores: 1.2, MemoryMB: 1110}},
	}
	if reading.WorkItems == nil || !slices.Equal(*reading.WorkItems, want) {
		t.Fatalf("items %+v", reading.WorkItems)
	}
	// They add up to the work, less the site (0.2 cores, 300 MB) and the kept sandbox (40 MB).
	if reading.Work != (manifest.Use{CPUCores: 2.9, MemoryMB: 4350}) {
		t.Fatalf("work %+v", reading.Work)
	}
	if fmt.Sprint(asked) != "[4e97 517e 5b0c 9a01 9a02 db01]" {
		t.Fatalf("asked of %v", asked)
	}
	for _, container := range []string{"5b0c", "db01", "9a01", "9a02"} {
		if err := os.RemoveAll(filepath.Join(host.proc, fmt.Sprint(pids[container]))); err != nil {
			t.Fatal(err)
		}
	}
	if reading, _ = reader.read(now.Add(10 * time.Second)); reading.WorkItems == nil || len(*reading.WorkItems) != 0 {
		t.Fatalf("items %+v with none at work", reading.WorkItems)
	}
	known = false
	if reading, _ = reader.read(now.Add(15 * time.Second)); reading.WorkItems != nil {
		t.Fatalf("items %+v of containers nobody knows", reading.WorkItems)
	}
}
