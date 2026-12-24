package vmusage

import (
	"cmp"
	"math"
	"path"
	"slices"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// owner is whose use a process is.
type owner int

const (
	// other is everything no list names, so a program nobody foresaw shows by its name.
	other owner = iota
	// work is what the machine is there for: a run, a GitHub job, a site.
	work
	// serving is what the system starts for the work, and Symphony's own.
	serving
)

// process is a running process of a Mac. Program is the path of its executable, or its name alone where the system does not
// tell the path.
type process struct {
	pid, parent int
	user        string
	program     string
	cpuCores    float64
	memoryMB    float64
}

func (p process) name() string { return path.Base(p.program) }

// The launchd jobs whose processes are work: a GitHub job's runner (jobvm).
const workJobs = "com.symphony.job."

// workUsers starts the accounts of a macOS host VM's sandboxes (macuser).
const workUsers = "symphony-run-"

// workFolders hold what only the work puts on a Mac: the files of the accounts it runs as, and its cache disk. A program run
// from them is work, whoever started it: launchd starts an app under test, not the job. The last is the VMs themselves, on
// the Mac that runs them.
var workFolders = []string{"/Users/symphony-", "/Volumes/SymphonyCache/", virtualMachine}

const virtualMachine = "/System/Library/Frameworks/Virtualization.framework/"

// jobStarter is the program a GitHub job's runner is started by (jobvm.JobStarter).
const jobStarter = "job-starter"

// agentPrograms are the names this agent's program has on a Mac: the host's and machine's own, and the one that serves in a
// ticket's VM.
var agentPrograms = []string{"symphony-agent", "ticket-agent"}

// servingPrograms are what macOS and the VM's tools start for the work, outside the job that asked, and Symphony's own.
var servingPrograms = []string{
	"testmanagerd", "WebDriverAgentRunner-Runner", "WebDriverAgentRunner", "WindowServer", "tart-guest-agent", "tart", "softnet",
	"automationmode-writer", "XCTestAgent", "DTServiceHub", "coresimulatord", "simdiskimaged", "launchd_sim",
}

// servingFolders hold Xcode with its services and simulators.
var servingFolders = []string{"/Applications/Xcode", "/Library/Developer/"}

// symphonyApp is in the path of what Symphony's app runs, in the Mac's Applications or a person's own.
const symphonyApp = "/Applications/Symphony.app/"

// attribution tells whose use each process of one reading is. A process is work when it or one that started it is; else
// Symphony's own or a server of the work when it or one that started it is; else other.
type attribution struct {
	byPID map[int]process
	// jobs are the launchd jobs' names by process, where they are known (powermetrics).
	jobs map[int]string
	// agent is this agent's own process.
	agent int
}

func (a attribution) isWork(p process) bool {
	return strings.HasPrefix(a.jobs[p.pid], workJobs) || strings.HasPrefix(p.user, workUsers) || p.name() == jobStarter || inFolders(p.program, workFolders)
}

func (a attribution) isAgent(p process) bool {
	return p.pid == a.agent || slices.Contains(agentPrograms, p.name())
}

func isServing(p process) bool {
	return slices.Contains(servingPrograms, p.name()) || inFolders(p.program, servingFolders) || strings.Contains(p.program, symphonyApp)
}

func inFolders(program string, folders []string) bool {
	return slices.ContainsFunc(folders, func(folder string) bool { return strings.HasPrefix(program, folder) })
}

func (a attribution) of(p process) owner {
	line := a.lineage(p)
	if slices.ContainsFunc(line, a.isWork) {
		return work
	}
	if at := slices.IndexFunc(line, a.isAgent); at >= 0 {
		// What the agent starts as another user is a sandbox's; what it starts as itself, or as root, reads or keeps the host.
		if p.user != line[at].user && p.user != "root" {
			return work
		}
		return serving
	}
	if slices.ContainsFunc(line, isServing) {
		return serving
	}
	return other
}

// lineage is p, then what started it, up to launchd, which is no one's.
func (a attribution) lineage(p process) []process {
	line := []process{p}
	for at, known := a.byPID[p.parent]; known && at.pid > 1 && len(line) <= len(a.byPID); at, known = a.byPID[at.parent] {
		line = append(line, at)
	}
	return line
}

// othersNamed is how many of the other processes a reading names by their CPU, and as many by their memory.
const othersNamed = 5

// maxName is the most of a process's name a reading keeps.
const maxName = 80

// tally adds up one reading's use by owner, and the others' by name.
type tally struct {
	cores, memoryMB [3]float64
	others          map[string]*[2]float64
}

func (t *tally) add(whose owner, name string, cpuCores, memoryMB float64) {
	t.cores[whose] += cpuCores
	t.memoryMB[whose] += memoryMB
	if whose != other {
		return
	}
	if t.others == nil {
		t.others = map[string]*[2]float64{}
	}
	if len(name) > maxName {
		name = strings.ToValidUTF8(name[:maxName], "")
	}
	if t.others[name] == nil {
		t.others[name] = &[2]float64{}
	}
	t.others[name][0] += cpuCores
	t.others[name][1] += memoryMB
}

func (t *tally) reading() manifest.ProcessReading {
	return manifest.ProcessReading{Work: t.use(work), Serving: t.use(serving), Other: t.use(other), OtherMost: t.most()}
}

func (t *tally) use(whose owner) manifest.Use {
	return manifest.Use{CPUCores: roundHundredth(t.cores[whose]), MemoryMB: int(math.Round(t.memoryMB[whose]))}
}

// most are the others that used most CPU, then those that hold most memory and are not among them.
func (t *tally) most() []manifest.ProcessUse {
	uses := make([]manifest.ProcessUse, 0, len(t.others))
	for name, used := range t.others {
		uses = append(uses, manifest.ProcessUse{Name: name, Use: manifest.Use{CPUCores: roundHundredth(used[0]), MemoryMB: int(math.Round(used[1]))}})
	}
	named := []manifest.ProcessUse{}
	for _, figure := range []func(manifest.ProcessUse) float64{
		func(one manifest.ProcessUse) float64 { return one.CPUCores },
		func(one manifest.ProcessUse) float64 { return float64(one.MemoryMB) },
	} {
		slices.SortFunc(uses, func(one, two manifest.ProcessUse) int {
			return cmp.Or(cmp.Compare(figure(two), figure(one)), cmp.Compare(one.Name, two.Name))
		})
		for _, one := range uses[:min(othersNamed, len(uses))] {
			if figure(one) > 0 && !slices.Contains(named, one) {
				named = append(named, one)
			}
		}
	}
	return named
}

func roundHundredth(value float64) float64 { return math.Round(value*100) / 100 }
