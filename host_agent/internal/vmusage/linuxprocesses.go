package vmusage

import (
	"bytes"
	"cmp"
	"maps"
	"math"
	"os"
	"path"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/machine"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// ticksPerSecond is the unit of /proc/<pid>/stat's CPU times, USER_HZ: 100 on every Linux Go runs on.
const ticksPerSecond = 100

// linuxProcesses reads a Linux host's processes from /proc, and what each systemd unit and container used from its cgroup,
// whose counters hold the processes that ended too.
type linuxProcesses struct {
	proc, cgroups string
	pageBytes     int
	// itemsOf is WorkItemsOf; nil tells no items apart.
	itemsOf func(containers []string) (map[string]manifest.WorkItem, bool)

	readAt time.Time
	// units are each unit's CPU time in seconds at the last reading, ticks each process's.
	units map[string]float64
	ticks map[linuxID]uint64
}

// linuxID tells a process from a later one of its pid.
type linuxID struct {
	pid     int
	started string
}

// linuxUnit is a unit or a container in one reading: its processes, and what they used themselves, in cores and MB.
type linuxUnit struct {
	processes       []linuxProcess
	cores, memoryMB float64
}

type linuxProcess struct {
	name            string
	cores, memoryMB float64
}

// read is what the processes used since the last reading; false at the first.
func (l *linuxProcesses) read(now time.Time) (manifest.ProcessReading, bool) {
	elapsed := now.Sub(l.readAt).Seconds()
	isFirst := l.readAt.IsZero() || elapsed <= 0
	units, ticks := l.readUnits(elapsed)
	seconds := map[string]float64{}
	var used tally
	containers := map[string]containerUse{}
	for name, unit := range units {
		whose := ownerOfUnit(name)
		cores, memoryMB := unit.cores, unit.memoryMB
		if total, known := l.unitSeconds(name); known {
			seconds[name] = total
			before := l.units[name]
			if total < before {
				before = 0
			}
			cores = max((total-before)/elapsed, 0)
		}
		if whose != other {
			if held, known := l.unitMemoryMB(name); known {
				memoryMB = held
			}
			used.add(whose, "", cores, memoryMB)
			if whose == work {
				containers[containerOf(name)] = containerUse{cores, memoryMB}
			}
			continue
		}
		for _, one := range unit.processes {
			used.add(other, one.name, one.cores, one.memoryMB)
		}
		if ended := cores - unit.cores; ended > 0 {
			used.add(other, path.Base(name), ended, 0)
		}
	}
	l.readAt, l.units, l.ticks = now, seconds, ticks
	reading := used.reading()
	if isFirst {
		return reading, false
	}
	reading.WorkItems = l.workItems(containers)
	return reading, true
}

// containerUse is what a container used in one reading.
type containerUse struct{ cores, memoryMB float64 }

// workItems adds up what the containers of each run and GitHub job used; nil while it is not known whose they are.
func (l *linuxProcesses) workItems(containers map[string]containerUse) *[]manifest.WorkItemUse {
	if l.itemsOf == nil {
		return nil
	}
	items, known := l.itemsOf(slices.Sorted(maps.Keys(containers)))
	if !known {
		return nil
	}
	used := map[manifest.WorkItem]containerUse{}
	for container, item := range items {
		sum := used[item]
		used[item] = containerUse{sum.cores + containers[container].cores, sum.memoryMB + containers[container].memoryMB}
	}
	uses := []manifest.WorkItemUse{}
	for item, sum := range used {
		uses = append(uses, manifest.WorkItemUse{WorkItem: item, Use: manifest.Use{CPUCores: roundHundredth(sum.cores), MemoryMB: int(math.Round(sum.memoryMB))}})
	}
	slices.SortFunc(uses, func(one, two manifest.WorkItemUse) int { return cmp.Compare(one.ID, two.ID) })
	return &uses
}

// readUnits reads every process, by its unit.
func (l *linuxProcesses) readUnits(elapsed float64) (map[string]*linuxUnit, map[linuxID]uint64) {
	units, ticks := map[string]*linuxUnit{}, map[linuxID]uint64{}
	entries, _ := os.ReadDir(l.proc)
	for _, entry := range entries {
		pid, err := strconv.Atoi(entry.Name())
		if err != nil {
			continue
		}
		folder := path.Join(l.proc, entry.Name())
		// One that ended since the folder was read has none of these.
		stat, statErr := os.ReadFile(folder + "/stat")
		cgroup, cgroupErr := os.ReadFile(folder + "/cgroup")
		name, started, used, ok := parseProcessStat(stat)
		if statErr != nil || cgroupErr != nil || !ok {
			continue
		}
		id := linuxID{pid, started}
		ticks[id] = used
		one := linuxProcess{name: name, memoryMB: l.processMemoryMB(folder), cores: float64(used-min(l.ticks[id], used)) / ticksPerSecond / elapsed}
		unit := unitOf(string(cgroup))
		if units[unit] == nil {
			units[unit] = &linuxUnit{}
		}
		units[unit].processes = append(units[unit].processes, one)
		units[unit].cores += one.cores
		units[unit].memoryMB += one.memoryMB
	}
	return units, ticks
}

// parseProcessStat reads /proc/<pid>/stat: the name, in parentheses, may hold anything; after it come the state (field 3),
// utime and stime (14 and 15) and starttime (22).
func parseProcessStat(stat []byte) (name, started string, ticks uint64, ok bool) {
	open, end := bytes.IndexByte(stat, '('), bytes.LastIndexByte(stat, ')')
	if open < 0 || end < open {
		return "", "", 0, false
	}
	fields := strings.Fields(string(stat[end+1:]))
	if len(fields) < 20 {
		return "", "", 0, false
	}
	user, userErr := strconv.ParseUint(fields[11], 10, 64)
	system, systemErr := strconv.ParseUint(fields[12], 10, 64)
	return string(stat[open+1 : end]), fields[19], user + system, userErr == nil && systemErr == nil
}

// processMemoryMB is a process's own memory, what it shares with others left out: resident less shared pages.
func (l *linuxProcesses) processMemoryMB(folder string) float64 {
	statm, _ := os.ReadFile(folder + "/statm")
	fields := strings.Fields(string(statm))
	if len(fields) < 3 {
		return 0
	}
	resident, _ := strconv.ParseFloat(fields[1], 64)
	shared, _ := strconv.ParseFloat(fields[2], 64)
	return max(resident-shared, 0) * float64(l.pageBytes) / (1 << 20)
}

// unitOf is the systemd unit or the container of a process, from its /proc/<pid>/cgroup: what is inside a container is the
// container's. "/" is no unit's, as the kernel's own threads.
func unitOf(cgroup string) string {
	found := "/"
	for _, line := range strings.Split(cgroup, "\n") {
		if _, rest, ok := strings.Cut(line, ":"); ok {
			if _, at, ok := strings.Cut(rest, ":"); ok && at != "" && at != "/" {
				found = at
			}
		}
	}
	parts := strings.Split(found, "/")
	for i, part := range parts {
		if i > 0 && parts[i-1] == "docker" || strings.HasSuffix(part, ".service") || strings.HasSuffix(part, ".scope") {
			return strings.Join(parts[:i+1], "/")
		}
	}
	return found
}

// ownerOfUnit is whose use a unit is. A host's containers are its runs' sandboxes, its GitHub runners and its sites; Docker
// and Symphony's units serve them.
func ownerOfUnit(unit string) owner {
	name := path.Base(unit)
	switch {
	case strings.HasPrefix(name, "docker-") && strings.HasSuffix(name, ".scope"), path.Base(path.Dir(unit)) == "docker":
		return work
	case strings.HasPrefix(name, "symphony-"), name == "docker.service", name == "containerd.service":
		return serving
	}
	return other
}

// containerOf is the id of the container a unit of ownerOfUnit's work is.
func containerOf(unit string) string {
	return strings.TrimSuffix(strings.TrimPrefix(path.Base(unit), "docker-"), ".scope")
}

// unitSeconds is the CPU time a unit used since it started; false where its cgroup does not say, and for "/", whose counter
// is the whole host's.
func (l *linuxProcesses) unitSeconds(unit string) (float64, bool) {
	if unit == "/" {
		return 0, false
	}
	microseconds, known := machine.ReadNamedNumbers(l.cgroups + unit + "/cpu.stat")["usage_usec"]
	return float64(microseconds) / 1e6, known
}

// unitMemoryMB is the memory a unit holds less its file cache.
func (l *linuxProcesses) unitMemoryMB(unit string) (float64, bool) {
	text, err := os.ReadFile(l.cgroups + unit + "/memory.current")
	held, parseErr := strconv.ParseUint(strings.TrimSpace(string(text)), 10, 64)
	stat := machine.ReadNamedNumbers(l.cgroups + unit + "/memory.stat")
	if err != nil || parseErr != nil || stat == nil {
		return 0, false
	}
	// "file" counts shared memory (tmpfs), which can't be dropped.
	cache := stat["file"] - min(stat["shmem"], stat["file"])
	return float64(held-min(cache, held)) / (1 << 20), true
}
