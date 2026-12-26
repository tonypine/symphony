package manifest

// UsageMinute is what a machine or a VM used in one minute that is over, reading by reading, and whose use it was. A report
// says each minute until Symphony took it; Symphony keeps the first it gets of one, told by its VM and its Minute.
type UsageMinute struct {
	// VM is the name of the VM a Mac made, which its agent reads; empty for the agent's own host or machine.
	VM string `json:"vm,omitempty"`
	// Kind is what the Mac made the VM for (MacosVMForTicket, MacosVMForJobs).
	Kind string `json:"kind,omitempty"`
	// Minute names the minute, by the agent's clock (RFC 3339). SecondsAgo is how long before the report it began.
	Minute     string `json:"minute"`
	SecondsAgo int    `json:"seconds_ago"`
	Cores      int    `json:"cores"`
	MemoryMB   int    `json:"memory_mb"`
	// WorkIDs are the runs and the GitHub runners at work in it.
	WorkIDs   []string         `json:"work_ids,omitempty"`
	Whole     []WholeReading   `json:"whole"`
	Processes []ProcessReading `json:"processes,omitempty"`
}

// WholeReading is one reading of the whole VM, Second seconds into the minute. A figure that could not be read is left out,
// never 0.
type WholeReading struct {
	Second int `json:"second"`
	// CPUCores is how many cores were busy since the reading before.
	CPUCores *float64 `json:"cpu_cores,omitempty"`
	// MemoryMB is what is in use, less the file cache.
	MemoryMB *int `json:"memory_mb,omitempty"`
	// SwapMB is what the swap holds, SwappedOutMB what was written to it since the reading before.
	SwapMB       *int     `json:"swap_mb,omitempty"`
	SwappedOutMB *float64 `json:"swapped_out_mb,omitempty"`
	DiskFreeGB   *float64 `json:"disk_free_gb,omitempty"`
}

// ProcessReading is one reading of the processes, by whose use it is: the work (a run, a GitHub job, a site), what serves
// it, and everything else, whose largest processes are named.
type ProcessReading struct {
	Second    int          `json:"second"`
	Work      Use          `json:"work"`
	Serving   Use          `json:"serving"`
	Other     Use          `json:"other"`
	OtherMost []ProcessUse `json:"other_most"`
	// WorkItems are what each run and each GitHub job at work used of Work, read with it. Empty is none at work, and nil
	// that the reading can't tell them apart. What Work holds and no item does is a site's, or a sandbox's that is kept
	// with no run going in it.
	WorkItems *[]WorkItemUse `json:"work_items,omitempty"`
}

// The kinds of a WorkItem.
const (
	WorkItemRun       = "run"
	WorkItemGitHubJob = "github_job"
)

// WorkItem is a run or a GitHub job at work, by the id UsageMinute's WorkIDs name it by: the run's, or the GitHub runner's
// that has the job.
type WorkItem struct {
	ID   string `json:"id"`
	Kind string `json:"kind"`
}

// WorkItemUse is what a WorkItem used, a run's own services with it.
type WorkItemUse struct {
	WorkItem
	Use
}

// Use is the cores that were busy and the memory held.
type Use struct {
	CPUCores float64 `json:"cpu_cores"`
	MemoryMB int     `json:"memory_mb"`
}

// ProcessUse is what the processes of one name used together.
type ProcessUse struct {
	Name string `json:"name"`
	Use
}

// VMDiagnostic is a report macOS wrote of a program that passed a limit of processor or disk writes, read in a job VM before
// the VM was deleted.
type VMDiagnostic struct {
	VM   string `json:"vm"`
	Name string `json:"name"`
	Text string `json:"text"`
}
