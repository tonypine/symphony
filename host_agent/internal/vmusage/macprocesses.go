package vmusage

import (
	"cmp"
	"slices"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// macProcesses puts together what top says of a Mac's processes (all of them, their memory, who started them) and what
// powermetrics does (what each launchd job used, to the last process that ended meanwhile). Where powermetrics says nothing,
// as on a Mac whose agent is not root, top's CPU figures stand.
type macProcesses struct {
	agent int
	// pathOf is the path of a process's executable.
	pathOf func(pid int) (string, error)

	mu           sync.Mutex
	coalitions   []coalition
	coalitionsAt time.Time
	// paths are the executables read, by process, with the name top gave each: a pid is another's when its name changes.
	paths map[int]knownPath
}

type knownPath struct{ name, path string }

func (m *macProcesses) keepCoalitions(coalitions []coalition, at time.Time) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.coalitions, m.coalitionsAt = coalitions, at
}

// reading is what top's sample, taken at at, and the last coalitions say.
func (m *macProcesses) reading(sample []process, at time.Time) manifest.ProcessReading {
	m.mu.Lock()
	defer m.mu.Unlock()
	coalitions := m.coalitions
	if at.Sub(m.coalitionsAt) > 2*processInterval {
		coalitions = nil
	}
	whose := attribution{byPID: map[int]process{}, jobs: map[int]string{}, agent: m.agent}
	for _, one := range m.withPaths(sample) {
		whose.byPID[one.pid] = one
	}
	for _, one := range coalitions {
		for pid := range one.byPID {
			whose.jobs[pid] = one.name
		}
	}
	var used tally
	for _, one := range whose.byPID {
		cores := one.cpuCores
		if coalitions != nil {
			cores = 0
		}
		used.add(whose.of(one), one.name(), cores, one.memoryMB)
	}
	for _, one := range coalitions {
		addCoalition(&used, whose, one)
	}
	return used.reading()
}

// addCoalition adds what a coalition's running processes used, each to its owner, and what its ended ones did to the owner
// of most of it, a job's to the work, and to nobody when none of it runs.
func addCoalition(used *tally, whose attribution, one coalition) {
	var cores [3]float64
	ended := one.cores
	for pid, share := range one.byPID {
		known, listed := whose.byPID[pid]
		if !listed {
			// It ended, or started, between top's sample and this one.
			continue
		}
		at := whose.of(known)
		cores[at] += share
		ended -= share
		used.add(at, known.name(), share, 0)
	}
	if ended <= 0 {
		return
	}
	owners := []owner{other, work, serving}
	most := slices.MaxFunc(owners, func(a, b owner) int { return cmp.Compare(cores[a], cores[b]) })
	if (attribution{jobs: map[int]string{0: one.name}}).isWork(process{}) {
		most = work
	} else if cores[most] == 0 {
		// Nothing of it runs any more (the system's own DEAD_TASKS_COALITION, or a group that came and went within the
		// sample): nobody is left to say whose it was, so it is nobody's, and stays in the VM's total only.
		return
	}
	used.add(most, one.name, ended, 0)
}

// withPaths is sample with each process's executable as its program, where the system tells it.
func (m *macProcesses) withPaths(sample []process) []process {
	kept := map[int]knownPath{}
	named := slices.Clone(sample)
	for i, one := range named {
		known, read := m.paths[one.pid]
		if !read || known.name != one.program {
			known = knownPath{name: one.program, path: one.program}
			if path, err := m.pathOf(one.pid); err == nil && path != "" {
				known.path = path
			}
		}
		kept[one.pid] = known
		named[i].program = known.path
	}
	m.paths = kept
	return named
}
