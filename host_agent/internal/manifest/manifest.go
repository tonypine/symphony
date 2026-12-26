// Package manifest holds what Symphony sends a host (GET /agent/manifest) and what the host sends
// back (POST /agent/report). The shapes are shared with the server through the contract fixtures in
// test/support/fixtures/host_agent/: the server's tests render the manifest fixture and accept the
// report fixture, and this package's tests decode and emit them.
package manifest

import "time"

// Manifest is everything one host runs: one Compose project per environment saved on it.
//
// Deploys are the versions of the environments' apps the host runs or is to start, each a project of its
// own beside the one it replaces. Nil is a Symphony that says nothing of deploys (one from before them),
// which takes none away; an empty list is a host with none.
type Manifest struct {
	ID       string    `json:"id"`
	Projects []Project `json:"projects"`
	Deploys  []Deploy  `json:"deploys"`
	// Adopted are the projects a person started by hand that Symphony took over, in their own folders.
	Adopted []Adopted `json:"adopted"`
	// Networks are the Docker networks made before any project: the projects name them, none owns them.
	Networks []string `json:"networks"`
	// ReservedMemoryMB is what the host's environments may use at most, those not deployed yet included, kept from the
	// host's slots for runs.
	ReservedMemoryMB int `json:"reserved_memory_mb"`
	// SiteData is how the data of the sites that are being moved to another host, or were, is to be here.
	SiteData []SiteData `json:"site_data"`
	// PullAhead are images a project will need soon (a moving site's maintenance page): pulled now when absent, so
	// that the project starts without a pull at the moment it is wanted.
	PullAhead []string `json:"pull_ahead,omitempty"`
	// Removals are the environments to take off the host for good.
	Removals []Removal `json:"removals"`
}

// The states of a SiteData. SiteDataFailed is a report's only.
const (
	// SiteDataReadOnly is data that is read and takes no write.
	SiteDataReadOnly = "read_only"
	SiteDataWritable = "writable"
	// SiteDataStopped is data a site left behind: its containers do not run, and they, their volumes and files stay.
	SiteDataStopped = "stopped"
	// SiteDataRemoved is such data that a person had removed: its containers, its volumes and its network go.
	SiteDataRemoved = "removed"
	SiteDataFailed  = "failed"
)

// SiteData is the state (State) the move ID wants a site's data in: the Compose project of its data and its services
// there.
type SiteData struct {
	ID       string   `json:"id"`
	Project  string   `json:"project"`
	Services []string `json:"services"`
	State    string   `json:"state"`
	// Enforced, of read-only data, has the site's database account lose what it could write with: the version of a site
	// that moves runs on it before the site is there for good.
	Enforced bool `json:"enforced,omitempty"`
}

// SiteDataReport is how the data a move named is: the state it was brought to, or SiteDataFailed and why.
type SiteDataReport struct {
	ID      string `json:"id"`
	Project string `json:"project"`
	State   string `json:"state"`
	Error   string `json:"error,omitempty"`
	// Enforced says that the data was brought to what SiteData's Enforced asks.
	Enforced bool `json:"enforced,omitempty"`
}

// Deploy is one version of an environment's app: its project, the images it runs by digest, pulled with a
// credential Symphony hands over for this deploy alone, the project its data is in, which must be healthy
// first, and the service whose container migrates the data once before the others start (empty for none).
//
// State is where Symphony has it: one that is DeployRunning is carried out, and any other is up and serving,
// or may be: it is kept up whatever the host remembers of it, and never taken down while it is in the manifest.
type Deploy struct {
	ID        string   `json:"id"`
	State     string   `json:"state"`
	Project   Project  `json:"project"`
	Images    []string `json:"images"`
	Data      string   `json:"data"`
	Migration string   `json:"migration"`
	// Hold has a deploy that runs wait once its images and its data are there, before anything of it starts.
	Hold bool `json:"hold,omitempty"`
	// Idle are the services that do not run while the site can't save: no visitor waits for them, and they could not
	// keep what they do.
	Idle []string `json:"idle,omitempty"`
	// Undo is the service, in the Compose profile undo, whose container undoes migrations once, when the deploy serves
	// and nothing of the version it replaced is left; empty for none.
	Undo string `json:"undo"`
	// UndoService is the undo's service whether it is to run or not: its container is never one of the site's.
	UndoService string `json:"undo_service,omitempty"`
}

// Adopted is a Compose project started by hand from Folder. With Remove its containers and networks go,
// never its volumes or files; else Services are kept running as they were made, and Joins adds its
// containers to networks. Connector is Symphony's own connector as a report names its services: the project is
// removed only while that one is healthy, since the project may hold the connector the site is reached through.
type Adopted struct {
	Project  string   `json:"project"`
	Folder   string   `json:"folder"`
	Services []string `json:"services"`
	Joins    []Join   `json:"joins"`
	Remove   bool     `json:"remove"`

	Connector string `json:"connector,omitempty"`
}

// Join is a service's container put on a network, reached there by Alias.
type Join struct {
	Service string `json:"service"`
	Network string `json:"network"`
	Alias   string `json:"alias"`
}

// The states of a DeployReport; its steps are in StepRunning, StepDone or StepFailed.
const (
	DeployRunning = "running"
	DeployStarted = "started"
	DeployFailed  = "failed"
)

// The steps of a deploy on its host, in order.
const (
	DeployStepPull    = "pull"
	DeployStepData    = "data"
	DeployStepMigrate = "migrate"
	DeployStepStart   = "start"
)

// DeployReport is where a deploy stands on the host: started once every service is healthy, failed with
// the reason and what the failed part printed (Output), no secret in either. MigrationOutput is the end of
// what its migration printed.
type DeployReport struct {
	ID              string       `json:"id"`
	Project         string       `json:"project"`
	State           string       `json:"state"`
	Steps           []DeployStep `json:"steps"`
	Error           string       `json:"error,omitempty"`
	Output          string       `json:"output,omitempty"`
	MigrationOutput string       `json:"migration_output,omitempty"`
	Undo            *UndoReport  `json:"undo,omitempty"`
}

// DeployStep is a step reached: running, done or failed, and how long it took once it ended.
type DeployStep struct {
	Name      string    `json:"name"`
	State     string    `json:"state"`
	StartedAt time.Time `json:"started_at"`
	Seconds   int       `json:"seconds"`
}

// The states of an AdoptedReport.
const (
	AdoptedKept    = "kept"
	AdoptedRemoved = "removed"
	AdoptedFailed  = "failed"
)

// AdoptedReport is what became of an adopted project; Error says why it could not be done. Aliases says of each
// alias its joins ask for whether a container has it on that network: an address sent to one that is missing
// reaches nothing. One that could not be read is not in it.
type AdoptedReport struct {
	Project string          `json:"project"`
	State   string          `json:"state"`
	Error   string          `json:"error,omitempty"`
	Aliases map[string]bool `json:"aliases,omitempty"`
}

// ProjectFacts is what a Compose project is on the host, read and never changed: its containers,
// networks, volumes, and the files of the folder it was started from, never their content.
type ProjectFacts struct {
	Name       string           `json:"name"`
	Containers []ContainerFacts `json:"containers"`
	Networks   []string         `json:"networks"`
	Volumes    []string         `json:"volumes"`
	Files      []FileFacts      `json:"files"`
}

// ContainerFacts is one container: Secrets are the files mounted under /run/secrets, by name.
type ContainerFacts struct {
	ID        string   `json:"id"`
	Name      string   `json:"name"`
	Service   string   `json:"service"`
	Folder    string   `json:"folder"`
	Image     string   `json:"image"`
	ImageID   string   `json:"image_id"`
	State     string   `json:"state"`
	Health    string   `json:"health"`
	StartedAt string   `json:"started_at"`
	Networks  []string `json:"networks"`
	Volumes   []string `json:"volumes"`
	Secrets   []string `json:"secrets"`
	// MemoryMB is its limit, 0 for none.
	MemoryMB int `json:"memory_mb,omitempty"`
	// Check is ServesApp for a data service whose password file opens what a deploy would connect to,
	// else why it does not; empty for any other container.
	Check string `json:"check,omitempty"`
	// DataBytes is how much a data service holds, in an answer that was asked for it.
	DataBytes *int64 `json:"data_bytes,omitempty"`
}

// ServesApp is the Check of a data service a deploy can connect to.
const ServesApp = "ok"

// FileFacts is one file: its path, size, mode (octal) and owner.
type FileFacts struct {
	Path string `json:"path"`
	Size int64  `json:"size"`
	Mode string `json:"mode"`
	UID  int    `json:"uid"`
	GID  int    `json:"gid"`
}

// Project is one environment as a Compose project: its files, written into the project's folder,
// and the secrets it reads, each fetched by name and written to its file.
type Project struct {
	Name     string            `json:"name"`
	Services []string          `json:"services"`
	Files    map[string]string `json:"files"`
	Secrets  []Secret          `json:"secrets"`
	// KeepUntilHealthy keeps the containers the project no longer names until those it names are healthy.
	KeepUntilHealthy bool `json:"keep_until_healthy"`
	// Volumes are the volumes with a size limit, which the agent makes before the project starts; none for a project
	// without one.
	Volumes []Volume `json:"volumes,omitempty"`
}

// Volume is a Docker volume the agent makes for one service of a project, by its whole name, and the most it may hold.
// The project's Compose file names it as external.
type Volume struct {
	Name        string `json:"name"`
	Service     string `json:"service"`
	SizeLimitMB int    `json:"size_limit_mb"`
}

// Secret names a secret of the vault and the file, relative to the project's folder, it is
// written to.
type Secret struct {
	Name string `json:"name"`
	File string `json:"file"`
}

// The statuses a report carries.
const (
	StatusLive     = "live"
	StatusApplying = "applying"
	StatusFailed   = "failed"
)

// Report is what the agent says after each pass: the manifest it applied, how each service is
// (keyed "project/service"), what the machine is and how loaded it is, its slots for runs, and why
// a pass failed.
type Report struct {
	Status         string            `json:"status"`
	HostManifestID string            `json:"host_manifest_id,omitempty"`
	Services       map[string]string `json:"services"`
	// ServicesAgeMS is how many milliseconds before the report the services were read, nil when they were
	// not. ServicesReadAt is that time, by the agent's own clock.
	ServicesAgeMS  *int      `json:"services_age_ms,omitempty"`
	ServicesReadAt time.Time `json:"-"`
	Machine        Machine   `json:"machine"`
	Capacity       *Capacity `json:"capacity,omitempty"`
	AgentVersion   string    `json:"agent_version"`
	// AgentDigest is the SHA-256 (lowercase hex) of the agent's own program, and AgentArch the
	// architecture it was built for, as Symphony serves the agent's binary (amd64, arm64,
	// windows-amd64, darwin-arm64): Symphony sends agent.update when the digest is not its build's.
	AgentDigest string `json:"agent_digest,omitempty"`
	AgentArch   string `json:"agent_arch,omitempty"`
	// AgentStartedAt is when the agent started (RFC 3339): Symphony ends a host's recovery on a
	// report from an agent started after the step.
	AgentStartedAt string `json:"agent_started_at,omitempty"`
	// HostVMs are a machine's host VMs as its hypervisor shows them, the first one first, and HostVM that one again, which
	// a Symphony from before several VMs reads; only a machine's agent sends them. An empty list is a machine that holds
	// none, as after a person deleted them; nil says nothing of them.
	HostVM  *HostVM   `json:"host_vm,omitempty"`
	HostVMs *[]HostVM `json:"host_vms,omitempty"`
	// DeletesVMs says the machine's agent takes vm.delete: Symphony asks it of no other. FirstVMDeleted, that a person
	// deleted the machine's first VM, so it is never made again.
	DeletesVMs     bool `json:"deletes_vms,omitempty"`
	FirstVMDeleted bool `json:"first_vm_deleted,omitempty"`
	// MacosVMs are the VMs a Mac made on demand, its tickets' and its job VMs, and MacosImage the image and the copy it makes
	// them from; nil from any other machine, and while they can't be read.
	MacosVMs   *[]MacosVM  `json:"macos_vms,omitempty"`
	MacosImage *MacosImage `json:"macos_image,omitempty"`
	// HardwareID is which hardware a machine is, the same through a new pairing: Symphony gives a machine
	// paired again the VM it made before.
	HardwareID string `json:"hardware_id,omitempty"`
	// OperatorAccess is how a person's SSH session reaches the host (symphony host ssh); only a macOS
	// host sends it.
	OperatorAccess *OperatorAccess `json:"operator_access,omitempty"`
	// HostCommands says the agent runs a person's commands on the host (symphony host ssh); only a
	// Linux host's sends it, and an agent from before it sends none.
	HostCommands bool `json:"host_commands,omitempty"`
	// VMSessions says the agent opens a person's live sessions on the VM (session.open): its shell, and a
	// Mac's desktop to watch. An agent from before them sends none.
	VMSessions bool `json:"vm_sessions,omitempty"`
	// Contents is what lives on the host beside its runs, which a recreate of it would erase; nil while
	// the agent has not looked yet, and from an agent before it.
	Contents *HostContents `json:"contents,omitempty"`
	// Runs are the runs the host started, one per sandbox (its latest), each saying whether its
	// runner is gone. Symphony ends a run whose runner is gone, and a run of the host it does not
	// list, as lost. Only a host with a sandbox driver sends it; an agent before it sends none, and
	// says nothing of its runs.
	Runs []Run `json:"runs"`
	// GitHubRunner is whether the host can run GitHub jobs, and GitHubRunners the runners it has: Symphony takes one that is
	// left out for gone, and null for a list the agent could not read.
	GitHubRunner  *GitHubRunnerReadiness `json:"github_runner,omitempty"`
	GitHubRunners []GitHubRunner         `json:"github_runners"`
	// JobVMFence is where a Mac's network fence for its job VMs stands (package jobvm); only a Mac's machine sends it.
	JobVMFence *JobVMFence `json:"job_vm_fence,omitempty"`
	// Desktop is the turns on the host's one desktop; nil for a host that has none to give.
	Desktop *Desktop `json:"desktop,omitempty"`
	// VMCheck is how a host VM stands with the checks a new one passes before it takes work; a host with none to pass,
	// such as one made before them, sends none.
	VMCheck *VMCheck `json:"vm_check,omitempty"`
	// UnclosedPasses are the QA passes whose apps are not known to be closed and whose runner was not
	// told (it is gone), and what holds the host's desktop now. Symphony tells each on its run's ticket,
	// and what still runs on the host.
	UnclosedPasses []UnclosedPass `json:"unclosed_passes,omitempty"`
	// CarriesDeploys says the host carries deploys out: Symphony deploys to no other, such as one whose
	// agent is from before them. Deploys is where each stands, and Adopted what became of each project
	// Symphony took over.
	CarriesDeploys bool            `json:"carries_deploys,omitempty"`
	Deploys        []DeployReport  `json:"deploys,omitempty"`
	Adopted        []AdoptedReport `json:"adopted,omitempty"`
	// DataBytes is how much the data of each Compose project with a Postgres or a Redis holds.
	DataBytes map[string]int64 `json:"data_bytes,omitempty"`
	// MovesSites says the host can give a site's data to another host and take one's; SiteData is how the data of each
	// move is.
	MovesSites bool             `json:"moves_sites,omitempty"`
	SiteData   []SiteDataReport `json:"site_data,omitempty"`
	// CarriesUndo and CarriesRemovals say the host runs a deploy's undo and takes environments away.
	CarriesUndo     bool            `json:"carries_undo,omitempty"`
	CarriesRemovals bool            `json:"carries_removals,omitempty"`
	Removals        []RemovalReport `json:"removals,omitempty"`
	// Stopping are the projects under the agent's root that the manifest HostManifestID does not name and that are still
	// there: empty for none, nil when that is not known.
	Stopping *[]string `json:"stopping,omitempty"`
	// FileStorage is whether the host can hold a site's file storage; nil from an agent before it.
	FileStorage *FileStorageReadiness `json:"file_storage,omitempty"`
	// Usage is nil when it could not be read, and on a host that runs no environments.
	Usage *Usage `json:"usage,omitempty"`
	// UsageMinutes are the minutes no accepted report held yet of the host or machine itself and of the VMs a Mac made, and
	// VMDiagnostics what macOS wrote in job VMs that went since.
	UsageMinutes  []UsageMinute  `json:"usage_minutes,omitempty"`
	VMDiagnostics []VMDiagnostic `json:"vm_diagnostics,omitempty"`
	// MissedReports are the reports right before this one that Symphony did not take; nil for none.
	MissedReports *MissedReports `json:"missed_reports,omitempty"`
	Error         string         `json:"error,omitempty"`
}

// FileStorageReadiness is whether the host can make volumes with a size limit, why not (Reason), and how much disk it has
// to give them. RoomGB is always said: a zero is a host with no room left.
type FileStorageReadiness struct {
	Ready  bool   `json:"ready"`
	Reason string `json:"reason,omitempty"`
	RoomGB int    `json:"room_gb"`
}

// MissedReports are reports of an agent that got no answer, or a refusal: how many, when the first was sent (RFC 3339)
// and why the last one was not taken.
type MissedReports struct {
	Count int    `json:"count"`
	Since string `json:"since"`
	Error string `json:"error"`
}

// The states of a GitHubRunner.
const (
	GitHubRunnerStarting = "starting"
	GitHubRunnerRunning  = "running"
	GitHubRunnerEnded    = "ended"
)

// GitHubRunnerReadiness is whether a host can run GitHub jobs, or why not, in a person's words.
type GitHubRunnerReadiness struct {
	Ready   bool   `json:"ready"`
	Problem string `json:"problem,omitempty"`
	// Full says the only problem is that the host has no place left now: Symphony counts its places itself.
	Full bool `json:"full,omitempty"`
}

// Where a Mac's network fence for its job VMs stands (JobVMFence.State).
const (
	// JobVMFenceInstalled: the root-owned copy is there, with its set-user-ID bit, and is the pinned version.
	JobVMFenceInstalled = "installed"
	// JobVMFenceReadyToInstall: the pinned version is fetched and checked, at Source, for a person to install.
	JobVMFenceReadyToInstall = "ready_to_install"
	// JobVMFenceFetching: the agent is fetching the pinned version.
	JobVMFenceFetching = "fetching"
	// JobVMFenceFailed: the last fetch failed, Problem says why.
	JobVMFenceFailed = "failed"
)

// JobVMFence is where a Mac's network fence for its job VMs stands: its State, the absolute path of the fetched and
// checked program while it is ready to install (Source), the pinned Version and the SHA-256 of the program file itself,
// and why the last fetch failed.
type JobVMFence struct {
	State   string `json:"state"`
	Source  string `json:"source,omitempty"`
	Version string `json:"version"`
	SHA256  string `json:"sha256"`
	Problem string `json:"problem,omitempty"`
}

// GitHubRunner is a runner on the host. One that ended says why when it did not end by itself (Broke), and the last it printed.
// TookJob says that GitHub gave it a job, as its own program said, whether or not Symphony has heard of it from GitHub.
type GitHubRunner struct {
	ID      string `json:"id"`
	State   string `json:"state"`
	TookJob bool   `json:"took_job,omitempty"`
	Broke   bool   `json:"broke,omitempty"`
	Why     string `json:"why,omitempty"`
	Output  string `json:"output,omitempty"`
	// Disks are the job's own disks, told once it ended: none from a Mac, or of a runner the agent itself ended.
	Disks []GitHubRunnerDisk `json:"disks,omitempty"`
	// MemoryKill is told once it ended, when the system killed a process of the job for memory. The job may have ended by
	// itself all the same: the step whose process it was fails, with status 137.
	MemoryKill *GitHubRunnerMemoryKill `json:"memory_kill,omitempty"`
}

// GitHubRunnerMemoryKill is how many Processes of a job the system killed for memory, the most the job was seen to use, in MB,
// 0 when it was not read, and what was guaranteed to it, 0 for one that did not share its VM's memory with the runs.
type GitHubRunnerMemoryKill struct {
	Processes    int `json:"processes"`
	UsedMB       int `json:"used_mb,omitempty"`
	GuaranteedMB int `json:"guaranteed_mb,omitempty"`
}

// GitHubRunnerDisk is one of a job's own disks (package githubrunner, disks.go), of SizeBytes: Name is docker or cache.
type GitHubRunnerDisk struct {
	Name      string `json:"name"`
	SizeBytes int64  `json:"size_bytes"`
	// Reused is whether the job started from what the repository's last job in the place left, and MadeWhy why not.
	Reused  bool   `json:"reused"`
	MadeWhy string `json:"made_why,omitempty"`
	// Start is what the disk held as the job started, End as it ended, and Peak the most it was seen to hold, bytes and
	// files each at its own moment. One that could not be measured is nil, and Problem says why.
	Start   *DiskUse `json:"start,omitempty"`
	Peak    *DiskUse `json:"peak,omitempty"`
	End     *DiskUse `json:"end,omitempty"`
	Problem string   `json:"problem,omitempty"`
	// Full is whether the job had next to no room left on it, for bytes or for files, at any time.
	Full bool `json:"full,omitempty"`
}

// DiskUse is what a file system holds and the most a program that is not the system's own can have it hold, in bytes and
// in files (inodes).
type DiskUse struct {
	UsedBytes  int64 `json:"used_bytes"`
	SizeBytes  int64 `json:"size_bytes"`
	UsedInodes int64 `json:"used_inodes"`
	Inodes     int64 `json:"inodes"`
}

// Desktop is whose turn it is on a macOS host's one desktop, nil for no one's, and who waits for one, the next first.
type Desktop struct {
	Holder  *DesktopTurn  `json:"holder"`
	Waiting []DesktopTurn `json:"waiting"`
}

// The kinds of a DesktopTurn.
const (
	DesktopTurnQA           = "qa"
	DesktopTurnEndToEndTest = "end_to_end_test"
)

// DesktopTurn is a ticket's work that has the desktop, or waits for it, since Since (RFC 3339), named by its Sandbox.
type DesktopTurn struct {
	Kind    string `json:"kind"`
	Sandbox string `json:"sandbox,omitempty"`
	Since   string `json:"since"`
}

// UnclosedPass is a QA pass (PassID, its run's id, or "" for what no pass this agent knows left) and what
// the host says of it (State): its app still runs, Detail naming it and Programs the programs, the same from
// one report to the next whatever their pids, and holding the host's desktop or not; no one could check,
// Detail saying why; or what was said of it before is over, nothing of it left.
type UnclosedPass struct {
	PassID       string   `json:"pass_id,omitempty"`
	State        string   `json:"state"`
	HoldsDesktop bool     `json:"holds_desktop,omitempty"`
	Programs     []string `json:"programs,omitempty"`
	Detail       string   `json:"detail"`
}

// HostContents is what lives on a host beside its runs, by Compose project; Error says why it could not
// be read, and what lives there is then not known. AgeSeconds is how long before the report it was read.
type HostContents struct {
	Projects []ProjectContents `json:"projects"`
	Error    string            `json:"error,omitempty"`
	// AgeSeconds is counted on the host, so Symphony dates it by its own clock.
	AgeSeconds int `json:"age_seconds"`
	// NoDocker: a Mac with no docker anywhere, so no container and no volume (apply.FindMacDocker).
	NoDocker bool `json:"no_docker,omitempty"`
}

// ProjectContents is one Compose project's containers and volumes, or those of one container or
// volume outside any, under its own name.
type ProjectContents struct {
	Name       string   `json:"name"`
	Containers int      `json:"containers"`
	Volumes    []string `json:"volumes,omitempty"`
}

// The states of an UnclosedPass.
const (
	PassStillRunning = "still_running"
	PassNotChecked   = "not_checked"
	PassGone         = "gone"
)

// OperatorAccess is the SSH access the host's provisioning gave a person: the public key it lets in
// and the host's own public key, which Symphony pins. A host that was not given it is not Provisioned; Error says why its access could not be read.
type OperatorAccess struct {
	Provisioned   bool   `json:"provisioned"`
	AuthorizedKey string `json:"authorized_key,omitempty"`
	HostKey       string `json:"host_key,omitempty"`
	Error         string `json:"error,omitempty"`
}

// Run is a run the host holds: its id, whether its run.start is still being carried out
// (Starting: its sandbox being made, its image pulled, its runner started), and whether its runner
// is gone (its sandbox runs no runner past the start's grace, so the run cannot report again). A
// starting run's runner is never gone. A run whose start began on this agent says its setup steps
// (SetupSteps), until a report carried them once its start ended. A run whose runner the agent saw
// end says how (RunnerEnd), and its runner is gone at once.
type Run struct {
	RunID      string     `json:"run_id"`
	Starting   bool       `json:"starting"`
	RunnerGone bool       `json:"runner_gone"`
	RunnerEnd  *RunnerEnd `json:"runner_end,omitempty"`
	// HostRestarted says the host restarted since this run's runner was started (a power cut, a restart of its
	// machine), which is what ended the runner: the run was cut off, it did not fail.
	HostRestarted bool `json:"host_restarted,omitempty"`
	// OutOfMemoryMB is what the sandbox used when the system killed it, or a process of it, for memory while this run,
	// whose runner is gone, was in it, and GuaranteedMemoryMB what was guaranteed to it: zero on a host whose runs share
	// no memory.
	OutOfMemoryMB      int         `json:"out_of_memory_mb,omitempty"`
	GuaranteedMemoryMB int         `json:"guaranteed_memory_mb,omitempty"`
	SetupSteps         []SetupStep `json:"setup_steps,omitempty"`
}

// RunnerEnd is how a run's runner process ended: its exit status as the system says it ("exit
// status 1") and the end of what it printed (sandbox.OutputTail). Symphony records it as why a run
// that never reported its end ended.
type RunnerEnd struct {
	Status string `json:"status"`
	Output string `json:"output,omitempty"`
}

// The states of a setup step.
const (
	StepRunning = "running"
	StepDone    = "done"
	StepCached  = "cached"
	StepFailed  = "failed"
)

// SetupStep is one setup step of a run's start (sandbox.SetupSteps): its name, its state, when it
// started and ended (RFC 3339), why it failed, and while it runs, how far it got in bytes when it
// can tell (an image pull).
type SetupStep struct {
	Step       string `json:"step"`
	State      string `json:"state"`
	StartedAt  string `json:"started_at"`
	EndedAt    string `json:"ended_at,omitempty"`
	Error      string `json:"error,omitempty"`
	BytesDone  int64  `json:"bytes_done,omitempty"`
	BytesTotal int64  `json:"bytes_total,omitempty"`
}

// How a new host VM stands with its checks (VMCheck.State).
const (
	VMCheckRunning = "running"
	VMCheckPassed  = "passed"
	VMCheckFailed  = "failed"
)

// VMCheck is how a new host VM stands with its checks, and which one fails, in a person's words.
type VMCheck struct {
	State  string `json:"state"`
	Failed string `json:"failed,omitempty"`
}

// HostVM is the state of one host VM a machine's agent owns: its name on the machine and its host, when it was made for
// this machine, Hyper-V's state of it ("Running",
// "Off", or "Missing" when there is none), its heartbeat, whether the guest answers at its fixed
// address, and that address; and how the last command Symphony sent for it ended, until a report
// has carried it.
type HostVM struct {
	HostID string `json:"host_id,omitempty"`
	Name   string `json:"name,omitempty"`
	// Stopped: a person stopped it from Symphony, and it stays so until they start it.
	Stopped bool `json:"stopped,omitempty"`
	// Making: the agent is making it now, which may take over an hour; nothing is expected of its host meanwhile.
	Making bool `json:"making,omitempty"`
	// Deleting: a person deletes it for good, and the agent is at it. Deleted: it is gone, and never made again; said while
	// Symphony still names the VM.
	Deleting       bool           `json:"deleting,omitempty"`
	Deleted        bool           `json:"deleted,omitempty"`
	State          string         `json:"state"`
	Heartbeat      string         `json:"heartbeat,omitempty"`
	GuestReachable bool           `json:"guest_reachable"`
	Address        string         `json:"address,omitempty"`
	LastCommand    *HostVMCommand `json:"last_command,omitempty"`
	// EarlierFailures are commands for the VM that failed and that a later one came after before a report carried them,
	// oldest first: Symphony records each for its own change or step.
	EarlierFailures []*HostVMCommand `json:"earlier_failures,omitempty"`
	// The VM's cores, memory and disk now: Symphony settles a settings change from them when the
	// command's outcome was lost.
	CPUCores int `json:"cpu_cores,omitempty"`
	MemoryGB int `json:"memory_gb,omitempty"`
	DiskGB   int `json:"disk_gb,omitempty"`
	// ImageDiskGB is the least disk a VM made now would have (a Mac's image's): Symphony keeps the
	// disk setting from going below it. Omitted where there is no floor.
	ImageDiskGB int `json:"image_disk_gb,omitempty"`
	// The owner the notes of a VM that is another pairing's name (its machine's host and its own), so
	// Symphony gives the VM to this machine when it knows that host.
	OwnerMachineID string `json:"owner_machine_id,omitempty"`
	OwnerHostID    string `json:"owner_host_id,omitempty"`
}

// What a MacosVM is for (MacosVM.Kind).
const (
	MacosVMForTicket = "ticket"
	MacosVMForJobs   = "job"
)

// Where a MacosVM stands (MacosVM.State).
const (
	MacosVMMaking   = "making"
	MacosVMStarting = "starting"
	MacosVMOn       = "on"
	MacosVMOff      = "off"
	MacosVMDeleting = "deleting"
)

// MacosVM is a VM a Mac made on demand: a ticket's, its Key the ticket's sandbox, or the job VM of a repository, its Key.
type MacosVM struct {
	Name string `json:"name"`
	Kind string `json:"kind"`
	Key  string `json:"key"`
	// State is where it stands and Since when it got there; MadeAt is when it was made. Both RFC 3339, empty while not known.
	State  string `json:"state"`
	Since  string `json:"since,omitempty"`
	MadeAt string `json:"made_at,omitempty"`
	// CPU and MemoryMB are what it was made with, DiskGB what it uses of the Mac's disk.
	CPU      int `json:"cpu,omitempty"`
	MemoryMB int `json:"memory_mb,omitempty"`
	DiskGB   int `json:"disk_gb,omitempty"`
	// Failed is why its last start or its deletion failed, until one goes through.
	Failed string `json:"failed,omitempty"`
}

// Where the copy a Mac makes its VMs from stands (MacosCopy.State).
const (
	MacosCopyReady   = "ready"
	MacosCopyMaking  = "making"
	MacosCopyFailed  = "failed"
	MacosCopyMissing = "missing"
)

// MacosImage is the macOS image a Mac's VMs come from, and the copy of it that is set up, which they are cloned from.
type MacosImage struct {
	Reference string `json:"reference"`
	// MacosVersion and XcodeVersion are the copy's; empty until one said it.
	MacosVersion string    `json:"macos_version,omitempty"`
	XcodeVersion string    `json:"xcode_version,omitempty"`
	DiskGB       int       `json:"disk_gb,omitempty"`
	Copy         MacosCopy `json:"copy"`
}

// MacosCopy is where the copy stands, and why its last making failed.
type MacosCopy struct {
	State  string `json:"state"`
	Failed string `json:"failed,omitempty"`
}

// HostVMCommand is how a command for the VM ended, as vm.* whichever VM it was for: done, or the error that stopped it.
type HostVMCommand struct {
	Type  string `json:"type"`
	OK    bool   `json:"ok"`
	Error string `json:"error,omitempty"`
	// StepID is the step the command carried, so how an earlier one ended is not taken for the current one's.
	StepID string `json:"step_id,omitempty"`
}

// Machine is what the host is and how much of it is in use; a figure the host could not read is left out, since a zero would
// say it is idle.
type Machine struct {
	VCPU       int      `json:"vcpu"`
	RAMGB      float64  `json:"ram_gb,omitempty"`
	DiskGB     float64  `json:"disk_gb,omitempty"`
	CPUPercent *float64 `json:"cpu_percent,omitempty"`
	RAMUsedMB  *float64 `json:"ram_used_mb,omitempty"`
	// RAMAvailableMB goes with the host's Capacity.
	RAMAvailableMB float64  `json:"-"`
	DiskUsedGB     *float64 `json:"disk_used_gb,omitempty"`
	// DiskFreeGB is the free space of the disk a machine keeps its host VM on: what the VM's disk
	// may grow into.
	DiskFreeGB float64 `json:"disk_free_gb,omitempty"`
	// VMPlatform is the platform the host runs on: "hyperv" (a host VM on a Windows machine),
	// "orbstack" (OrbStack's Linux VM on a Mac) or "none". Symphony places an Android emulator's
	// runs by it (Placement.pick_in_order).
	VMPlatform string `json:"vm_platform,omitempty"`
}

// Capacity is how many tickets' runs the host takes at once, and how many are going, and the kind of
// runs it takes them for (HostKind: "linux" or "macos"), which Symphony places runs by; and what
// its sandboxes offer a run beyond their kind (Capabilities: a runtime and its version, such as
// node: "24", or a permission granted), which places the runs that require it. Platform is what
// its sandboxes run, as Symphony names a runner tarball (linux-arm64): Symphony sends that
// platform's runner. RunImages are the run images a host that pulls its own holds: a run on one of
// them needs no image pull credential. ClaudeCode is how the host stands with the Claude Code
// version Symphony pins (ClaudeCodeStatus): a run waits until it is ready.
type Capacity struct {
	HostKind   string `json:"host_kind"`
	Platform   string `json:"platform,omitempty"`
	SlotsTotal int    `json:"slots_total"`
	// SlotsUsed are the places held: the sandboxes with a run that is going (PlacesByRuns).
	SlotsUsed int `json:"slots_used"`
	// PlacesByRuns says how this agent counts a place: held by a run that is going (one of the report's Runs that is
	// Starting or whose runner is not gone), never by a sandbox's folder. It declines a run's start as full only when
	// the other sandboxes with such a run take every place. An agent from before it does not say it, and counted
	// every sandbox.
	PlacesByRuns bool `json:"places_by_runs"`
	// Sandboxes are the names of the sandboxes on the host's disk, with a run in them or not. None holds a place by
	// being there: Symphony reads the list to find the ones to remove.
	Sandboxes []string `json:"sandboxes"`
	// MemoryAvailableMB is the memory the host has left; nil where it can't be read.
	MemoryAvailableMB *int              `json:"memory_available_mb,omitempty"`
	Capabilities      map[string]string `json:"capabilities,omitempty"`
	RunImages         []string          `json:"run_images,omitempty"`
	ClaudeCode        *ClaudeCodeStatus `json:"claude_code,omitempty"`
}

// The states of the pinned Claude Code on a host (ClaudeCodeStatus.State).
const (
	// ClaudeCodeFetching: the host is fetching it for the first time.
	ClaudeCodeFetching = "fetching"
	// ClaudeCodeReady: the host holds it, checked.
	ClaudeCodeReady = "ready"
	// ClaudeCodeRetrying: the last fetch failed (the network, a stall, the disk) and the host tries
	// again at NextAttemptAt.
	ClaudeCodeRetrying = "retrying"
	// ClaudeCodeMismatch: what Anthropic serves is not the SHA-256 Symphony pins; the host does not
	// try again until the pin changes.
	ClaudeCodeMismatch = "mismatch"
)

// ClaudeCodeStatus is how the host stands with the Claude Code version Symphony pins: its state,
// why the last fetch failed, and when the host tries again (RFC 3339, while retrying).
type ClaudeCodeStatus struct {
	Version       string `json:"version"`
	State         string `json:"state"`
	Error         string `json:"error,omitempty"`
	NextAttemptAt string `json:"next_attempt_at,omitempty"`
}
