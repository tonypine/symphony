// Package jobvm runs a Mac's GitHub jobs in a job VM of their repository's (githubrunner.Machine), which the Mac's own
// agent (`symphony-agent -machine`) owns beside its host VMs:
//
//   - a job VM is a tart VM cloned from the job copy (jobcopy.go), named NamePrefix and the repository's key: the job
//     copy, made once from the set-up's copy, holds all a job VM has, so nothing is set in it at its start; it is made
//     when a runner of the repository starts and none is there;
//   - Symphony decides when it goes, not its last runner (Keep, settle): one with no runner left stays while Symphony's
//     latest answer names its repository, and goes when it does not, or when Symphony did not answer for KeepFor. Any
//     doubt about one ends in its deletion, the one clean-up that always works: a guest that went silent or stopped
//     (lostVM), or that ended no removal of a runner for as long (Remove), a removal that failed in any way while the
//     guest answered, a launch that never ended, a job whose code was not its repository's (spend: no new runner,
//     deleted once none of its runners is left; Distrust: its runners that took no job yet are stopped at once, and its
//     repository's cache disk goes with it), a job copy that is no longer this agent's;
//   - the Mac's record of a job VM on disk is its state (vmRecord): making, ready, spent or deleting, written whole
//     before the action it permits and read back at the agent's start, so an agent that starts again knows what the one
//     before it knew. A deletion that failed stays recorded and is tried again at every look, start and agent's start;
//     no VM is ever cloned over one that is left;
//   - nothing the VM says is trusted beyond what it is: a job is an administrator in it. What is read from it is bounded
//     and checked as the small value it must be, and never goes into a command line on the Mac; a VM is taken on at the
//     agent's start only when the Mac's own record says it passed its checks, with the runners the Mac recorded;
//   - it runs behind softnet's fence: it reaches the internet and not the Mac (fenceFlags), which is checked from inside
//     it at every start before any runner starts (checkFence);
//   - a cache disk of the repository's, a raw image on the Mac formatted on the Mac (cache.go), outlives it and is
//     mounted in it at CacheVolume;
//   - in it, the desktop user, an administrator logged in at boot, runs up to Settings.Slots runners at once, each a
//     launchd job of its desktop session whose program is JobStarter, which holds the screen grants; a runner's removal
//     ends the desktop user's processes that carry the job's mark or are in its process group (runners.go), and no
//     other: what a job started as root, or took out of both, outlives it until the VM is deleted;
//   - nothing in it talks to Symphony and no credential of Symphony's goes into it: the one secret that enters is a
//     runner's one-job configuration, on `tart exec`'s standard input.
//
// One job VM at most is on a Mac at a time: macOS runs two macOS VMs at once, and the tickets' host VM is the other.
package jobvm

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"log"
	"maps"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/githubrunner"
	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
	"github.com/tonypine/symphony/host_agent/internal/tart"
	"github.com/tonypine/symphony/host_agent/internal/vmusage"
)

const (
	// NamePrefix starts the name of every job VM, and of no other VM: the agent's start finds those an earlier agent
	// left by it.
	NamePrefix = "symphony-job-"
	// FenceFolder holds Symphony's root-owned copy of softnet, which tart finds on its PATH.
	FenceFolder = "/Library/Application Support/Symphony/bin"
	// CacheVolume is where the cache disk mounts in a job VM, by itself.
	CacheVolume = "/Volumes/SymphonyCache"
	// JobStarter is the program each runner's launchd job runs, which the job copy has (the agent's own program): the
	// screen grants are its, and it stays the responsible process of all a job starts.
	JobStarter = "/opt/symphony/job-starter"
	// TicketAgent is where a ticket's VM, a clone of the job copy too, has the agent's program that serves in it: the job
	// copy has its screen grants, and macOS's record that it asked about them, before the program is there.
	TicketAgent = "/opt/symphony/ticket-agent"
	// agentProgram is where a set-up's copy has its host agent, which sets the VM up: the job copy's is this agent's own
	// program too. Under JobStarter's name the program starts jobs and does nothing else.
	agentProgram = "/opt/symphony/symphony-agent"
	// buildCommand is symphony-build, on the PATH of a job and of a ticket's run: a link to agentProgram, which is the
	// build store's command under that name (package buildstore).
	buildCommand = "/usr/local/bin/symphony-build"
	// DesktopUser is who runs the runners in a job VM: the set-up copy's desktop user (macuser.DesktopUser), which the job
	// copy logs in at boot and makes an administrator.
	DesktopUser = "symphony-desktop"
	// vmLabel starts the label of the launchd job that runs a job VM on the Mac; jobLabel that of a runner's in the VM.
	vmLabel  = "com.tonypine.symphony.job-vm."
	jobLabel = "com.symphony.job."
)

// Settings are a job VM's size and how many runners it runs at once.
type Settings struct {
	CPUs, MemoryMB, Slots, CacheGB int
}

// DefaultSettings are a job VM's when Symphony said none.
var DefaultSettings = Settings{CPUs: 8, MemoryMB: 6144, Slots: 1, CacheGB: 80}

// MaxSlots is the most runners a job VM runs at once.
const MaxSlots = 4

// normal is s with the defaults for what it leaves out, and its slots within 1 to MaxSlots.
func (s Settings) normal() Settings {
	if s.CPUs <= 0 {
		s.CPUs = DefaultSettings.CPUs
	}
	if s.MemoryMB <= 0 {
		s.MemoryMB = DefaultSettings.MemoryMB
	}
	if s.CacheGB <= 0 {
		s.CacheGB = DefaultSettings.CacheGB
	}
	s.Slots = min(max(s.Slots, 1), MaxSlots)
	return s
}

// repositoryForm is a repository's key (githubrunner's own form): it names the job VM and the cache disk.
var repositoryForm = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$`)

// idForm is a runner's id (githubrunner's own form): it names the runner's launchd job, folder and record.
var idForm = regexp.MustCompile(`^[A-Za-z0-9_]{1,64}$`)

// Machine is a Mac's job VMs, as githubrunner.Machine.
type Machine struct {
	// Tart, Launchctl, Hdiutil and Diskutil are the programs run on the Mac.
	Tart, Launchctl, Hdiutil, Diskutil string
	// Image is the image the set-up's copy was made of (tart.VM.Image).
	Image string
	// ImagesDir is the person's folder with the Xcode a set-up installs (tart.VM.ImagesDir), which may not be there.
	ImagesDir string
	// Dir is the machine's VM folder: the job VMs' launchd jobs and logs, the runners' records and the cache disks go
	// under it.
	Dir string
	// UID is the person's user id: a job VM runs in their session (gui/<uid>), as tart's VMs are the person's.
	UID int
	// Path is the PATH a job VM's tart runs with, after FenceFolder.
	Path string
	Run  Runner
	// Program is the folder of GitHub's runner program on the Mac, fetched and checked once (FetchGitHubRunner): the job
	// copy holds it. AgentProgram is this agent's own program, the job copy's job starter.
	Program      func(ctx context.Context) (string, error)
	AgentProgram string
	// GuestAgent is the pinned tart guest agent's program on the Mac, fetched and checked once (FetchGuestAgent): the job
	// copy runs it.
	GuestAgent func(ctx context.Context) (string, error)
	// Settings are what Symphony last said of the job VM's settings (DefaultSettings for what it left out).
	Settings func() Settings
	// Listen opens the port the fence check tries from the VM (net.Listen).
	Listen func(network, address string) (net.Listener, error)
	// Stat reads a file of the Mac (os.Stat); RootSetUID says whether it is root's with its set-user-ID bit.
	Stat       func(path string) (fs.FileInfo, error)
	RootSetUID func(fs.FileInfo) bool
	// Softnet is the fence's program fetched and checked once (FetchSoftnet), for a person to install (fence.go); FileDigest
	// is the SHA-256 of a file of the Mac (FileDigest when nil). FetchRetry is the least time between two fetches, once one
	// failed.
	Softnet    func(ctx context.Context) (string, error)
	FileDigest func(path string) (string, error)
	FetchRetry time.Duration
	// GuestWait is how long a VM's guest has to answer once it started, its desktop session to come, its cache disk to
	// mount and the job copy's VM to stop; RecoverWait is how long a job VM an earlier agent left has to answer, at this
	// agent's start. LaunchWithin is how long the guest has to end a runner's launch (two minutes when 0), and
	// RemoveWithin a runner's removal (five minutes when 0), which deletes all its job built.
	GuestWait, RecoverWait, LaunchWithin, RemoveWithin time.Duration
	// CopyRetry is the least time between two tries at the job copy, once one failed.
	CopyRetry time.Duration
	// Now is the time (time.Now).
	Now func() time.Time
	// AnswerWithin is how long the guest has to end a short command; Poll is the wait between two looks; ListFor is how
	// long one reading of the VM's runners stands for List.
	AnswerWithin, Poll, ListFor time.Duration
	Sleep                       func(time.Duration)
	Log                         *log.Logger
	// KeepFor is how long a job VM with no runner left stays without an answer of Symphony's (Keep): Symphony is away,
	// and the VM is not kept for nobody.
	KeepFor time.Duration
	// Addresses are the IPv4 addresses of this Mac's own interfaces, which the fence check tries from the VM besides its
	// gateway (MacAddresses).
	Addresses func() ([]string, error)
	// MacCores and MacMemoryMB are what this Mac has, 0 when unknown: a job VM is never set to more (MacHardware).
	MacCores, MacMemoryMB func() int

	// Changed, when set, is told that a job VM was made, started, or went, or the job copy did: the Mac's report is due.
	Changed func()
	// Usage, when set, reads what each job VM uses while it runs, and keeps the diagnostics of one that goes (usage.go).
	Usage *vmusage.Follower

	// background is the agent's life, which the job copy is made in; started is when this machine began, which KeepFor
	// counts from until Symphony answers.
	background context.Context
	started    time.Time
	// starter is the SHA-256 of AgentProgram, the job starter, read once (starterDigest).
	starter struct {
		once   sync.Once
		digest string
		err    error
	}
	// waiting, set by a test, is told what a start waits for before it blocks.
	waiting func(what string)
	// lifecycle is held while the job VM is made or deleted: a start that comes meanwhile waits for it.
	lifecycle sync.Mutex
	// copying is what is known of the job copy's making (jobcopy.go); fencing of the fence's fetch (fence.go).
	copying copying
	fencing fencing
	// places are the Mac's places for macOS VMs (places.go); copies is held to read while a ticket's VM is cloned from a
	// job copy, and whole while the older ones are deleted.
	places places
	copies sync.RWMutex
	// listing is held while the VM's runners are read; listed is the last reading, which ListFor long stands for a new one.
	listing sync.Mutex
	listed  struct {
		vm      *jobVM
		at      time.Time
		runners map[string]inVM
	}

	mu sync.Mutex
	// recovered is whether what an earlier agent left was found (recover): until it was, nothing else is done.
	recovered bool
	// vm is the job VM, nil while there is none ready. runners are the runners the Mac holds, by id, as their records
	// say; removing are those whose removal goes on, and launching those whose launch in the VM has not ended.
	vm        *jobVM
	runners   map[string]record
	removing  map[string]bool
	launching map[string]bool
	// leftover are the job VMs whose deletion failed, by name: their records say deleting, and each look tries again.
	leftover map[string]leftover
	// keeping is what Symphony's latest answer said of the job VMs to keep (Keep).
	keeping keeping
	// changed is closed, and made again, whenever a runner is forgotten, the job VM goes or its settings change: a start
	// that waits for a slot or for a spent VM's end looks again then.
	changed chan struct{}
	// unjudged is, by runner, when its removal first failed in a guest that answered nothing after it and was not lost
	// by that: a guest that answers a listing and no removal for GuestWait is lost all the same (Remove).
	unjudged map[string]time.Time
	// past is held while the runners that left their job VM are read or written (pastPath).
	past sync.Mutex
}

// keeping is what Symphony last said of the job VMs to keep: whether it answered since the agent's start, when, and the
// repositories it names (none from a Symphony before job_vm_keep: each job VM then goes with its last runner).
type keeping struct {
	answered     bool
	at           time.Time
	repositories map[string]bool
}

// jobVM is the job VM, as the Mac's record of it says: its repository, its desktop user's uid, the job copy it was cloned
// from (stale once that is no longer this agent's job copy), the runners that have a slot in it or left it by a removal
// that failed (had; one removed whole is remembered beside, pastPath), and why it is spent, "" while it is not: no runner
// starts in a spent or stale one any more, and it goes once none of its runners is left.
// untrusted says a job whose code was not its repository's ran in it: its repository's cache disk goes with it.
// silentSince is when its guest last stopped answering, zero while it answers.
type jobVM struct {
	name, repository string
	uid              string
	copy             string
	stale            bool
	spent            string
	untrusted        bool
	had              []string
	silentSince      time.Time
	made             making
}

// making is when a job VM was made, with which size, and since when it stands as its record says, times in RFC 3339; empty
// of one an earlier agent made.
type making struct {
	MadeAt   string `json:"made_at,omitempty"`
	Since    string `json:"since,omitempty"`
	CPUs     int    `json:"cpus,omitempty"`
	MemoryMB int    `json:"memory_mb,omitempty"`
}

// unusable is why no runner starts in the VM any more, "" while one may.
func (v *jobVM) unusable() string {
	switch {
	case v.spent != "":
		return v.spent
	case v.stale:
		return "it was cloned from a job copy that is no longer this agent's"
	}
	return ""
}

// record is the Mac's record of the VM as it stands: ready, or spent.
func (v *jobVM) record() vmRecord {
	kept := vmRecord{Repository: v.repository, State: stateReady, Copy: v.copy, Untrusted: v.untrusted, Runners: v.had, making: v.made}
	if v.spent != "" {
		kept.State, kept.Why = stateSpent, v.spent
	}
	return kept
}

// leftover is a job VM whose deletion failed: why it goes, and how the last try failed.
type leftover struct {
	why     string
	failure error
}

// jobsFolder is the desktop user's folder of GitHub's program, the slots and the runners in a job VM; the job copy holds
// the program in it.
const jobsFolder = "/Users/" + DesktopUser + "/symphony-jobs"

// jobs is the folder of the runners in the VM.
func (v *jobVM) jobs() string { return jobsFolder }

// record is a runner as the Mac keeps it (<Dir>/job-vms/runners/<id>.json): its repository, its slot once it has one,
// whether its VM ever said it ran, and, once its job VM went without it, why (Lost).
type record struct {
	Repository string `json:"repository"`
	Slot       int    `json:"slot"`
	Ran        bool   `json:"ran,omitempty"`
	Lost       string `json:"lost,omitempty"`
}

// in is whether the runner has a slot in job VM vm: it is of its repository, has a slot, and no job VM went without it.
func (r record) in(vm *jobVM) bool {
	return r.Repository == vm.repository && r.Slot > 0 && r.Lost == ""
}

// New is the Mac's job VMs, cloned from the job copy of the set-up's copy of image (jobcopy.go) by tart at tartPath,
// their files under dir.
func New(dir, tartPath, image string, logger *log.Logger) *Machine {
	agent, err := os.Executable()
	if err != nil {
		logger.Printf("the agent's own program: %v; this Mac cannot make its job VM's copy", err)
	}
	// With no home, no Xcode is there to share: the set-up says so when it needs one.
	home, _ := os.UserHomeDir()
	return &Machine{
		AgentProgram: agent, CopyRetry: 10 * time.Minute, Now: time.Now,
		Tart: tartPath, Launchctl: "/bin/launchctl", Hdiutil: "/usr/bin/hdiutil", Diskutil: "/usr/sbin/diskutil",
		Image: image, ImagesDir: tart.ImagesFolder(home), Dir: dir, UID: os.Getuid(), Path: os.Getenv("PATH"), Run: Exec{},
		Program:     FetchGitHubRunner(&runnerrelease.Cache{Root: filepath.Join(dir, "github-runner")}, runnerrelease.GitHubRunnerDownload(runnerrelease.GitHubRunnerReleases, http.DefaultClient, 0)),
		Softnet:     FetchSoftnet(&runnerrelease.Cache{Root: filepath.Join(dir, "softnet")}, runnerrelease.SoftnetDownload(runnerrelease.SoftnetReleases, http.DefaultClient, 0)),
		FetchRetry:  10 * time.Minute,
		GuestAgent:  FetchGuestAgent(filepath.Join(dir, "tart-guest-agent"), GuestAgentReleases, &http.Client{Timeout: 10 * time.Minute}),
		Settings:    func() Settings { return DefaultSettings },
		Listen:      net.Listen,
		Stat:        os.Stat,
		RootSetUID:  rootSetUID,
		GuestWait:   10 * time.Minute,
		RecoverWait: 30 * time.Second, ListFor: 2 * time.Second, AnswerWithin: 30 * time.Second, Poll: 5 * time.Second,
		LaunchWithin: defaultLaunchWithin, RemoveWithin: defaultRemoveWithin,
		Sleep: time.Sleep,
		Log:   logger, KeepFor: 10 * time.Minute, Addresses: MacAddresses, MacCores: macCores, MacMemoryMB: macMemoryMB,
		started: time.Now(),
	}
}

func (m *Machine) settings() Settings {
	if m.Settings == nil {
		return DefaultSettings
	}
	return m.Settings().normal()
}

// defaultLaunchWithin is how long a guest has to end a runner's launch: a sweep of at most six seconds, a few files, and
// at most a minute until launchd starts the job (startedFunction).
const defaultLaunchWithin = 2 * time.Minute

// defaultRemoveWithin is how long a runner's removal may take: a macOS app's checkout and build are gigabytes of small
// files, deleted while the VM's other job goes on.
const defaultRemoveWithin = 5 * time.Minute

// Ready is githubrunner.Machine: one answer for the whole Mac. It is nil while a job VM is there that a runner can start
// in (neither spent nor stale): a start for its repository needs nothing else, and one for another repository is Start's
// to decide. Else it is nil when no job VM waits for its deletion, the job VM's settings fit this Mac, tart, softnet's
// fence and the job copy are there, and a macOS VM can start: every running macOS VM counts but this Mac's own job VM
// that takes no new runner any more (spent or stale, a runner still in it). That one frees its place itself, and a start
// waits for it (ensureVM), so it is no reason to refuse one; the job copy's making does count it, and while it holds the
// place a making needs, Ready says so (goingOut) and starts none. A Mac with the set-up's copy and no job copy starts
// making it, beside (jobcopy.go); one with no fence installed starts fetching it, beside, for a person to install
// (fence.go).
func (m *Machine) Ready(ctx context.Context) error {
	if err := m.recover(ctx); err != nil {
		return err
	}
	m.settle(ctx)
	m.mu.Lock()
	healthy := m.vm != nil && m.vm.unusable() == ""
	// The Mac's own job VM on its way out, and why no runner starts in it.
	outgoing, unusable := "", ""
	if m.vm != nil && !healthy {
		outgoing, unusable = m.vm.name, m.vm.unusable()
	}
	left := m.leftSentence()
	m.mu.Unlock()
	if healthy {
		return nil
	}
	if left != nil {
		return left
	}
	if err := m.fits(m.settings()); err != nil {
		return err
	}
	if _, err := m.Stat(m.Tart); err != nil {
		return fmt.Errorf("This Mac has no tart at %s.", m.Tart)
	}
	if info, err := m.Stat(fencePath); err != nil || !m.RootSetUID(info) {
		return m.fenceMissing()
	}
	vms, err := m.localVMs(ctx)
	if err != nil {
		return fmt.Errorf("This Mac's VMs could not be read: %w", err)
	}
	if m.setUpCopy(vms) == "" {
		return errors.New("This Mac has no set-up copy of a VM yet.")
	}
	full, err := m.twoMacOSRunning(ctx, vms, outgoing)
	if err != nil {
		return fmt.Errorf("This Mac's VMs could not be read: %w", err)
	}
	if full {
		return errTwoMacOSVMs
	}
	if outgoing != "" && !m.jobCopyThere(vms) {
		// The making's VM would run beside it.
		if full, err = m.twoMacOSRunning(ctx, vms, ""); err != nil {
			return fmt.Errorf("This Mac's VMs could not be read: %w", err)
		}
		if full {
			return goingOut(unusable)
		}
	}
	return m.jobCopyReady(vms)
}

// goingOut is what Ready says while this Mac's own job VM, which takes no new runner for unusable, holds the place the
// job copy's making needs.
func goingOut(unusable string) error {
	return fmt.Errorf("This Mac's job VM takes no new runner (%s) and goes once its jobs ended; its job copy is made then.", unusable)
}

// leftSentence is, under mu, what Ready says while a job VM's deletion failed: which, why it goes and how the deletion
// failed; nil with none.
func (m *Machine) leftSentence() error {
	for _, name := range slices.Sorted(maps.Keys(m.leftover)) {
		left := m.leftover[name]
		return fmt.Errorf("This Mac's job VM %s is to be deleted (%s) and could not be, so no other is made; it is tried again at every look: %w", name, left.why, left.failure)
	}
	return nil
}

// twoMacOSVMs is why no job VM, nor the job copy's VM, can start: macOS runs two macOS VMs at once, and tart's own error
// says less. It is no failure of a making: nothing is kept of it, and the next look asks again.
const twoMacOSVMs = "This Mac already runs two macOS VMs."

var errTwoMacOSVMs error = twoMacOSVMsError{}

type twoMacOSVMsError struct{}

func (twoMacOSVMsError) Error() string { return twoMacOSVMs }

// NoPlace says it is a want of a free place, not of anything a person can mend (githubrunner.Runners.Readiness).
func (twoMacOSVMsError) NoPlace() bool { return true }

// twoMacOSRunning is whether two macOS VMs run that are neither the job copy's own VM nor the VM named except ("" for
// none). A job VM counts, whatever its state, for a job VM's making and for the job copy's making. Left out is only
// this Mac's own job VM where it goes before the next one starts: for Ready, the one that takes no new runner (a start
// waits for its end), and for another repository's start, the idle one that start deletes (ensureVM).
func (m *Machine) twoMacOSRunning(ctx context.Context, vms map[string]string, except string) (bool, error) {
	running, err := m.macOSRunning(ctx, vms)
	if err != nil {
		return false, err
	}
	delete(running, copyMakingName)
	delete(running, except)
	return len(running) >= macOSPlaces, nil
}

// vmSystem is the system VM name runs, as `tart get` says it: darwin or linux.
func (m *Machine) vmSystem(ctx context.Context, name string) (string, error) {
	output, err := m.Run.Run(ctx, nil, m.Tart, "get", name, "--format", "json")
	if err != nil {
		return "", err
	}
	var described struct{ OS string }
	if err := json.Unmarshal([]byte(strings.TrimSpace(output)), &described); err != nil {
		return "", fmt.Errorf("tart get answered %q: %w", tail(output, 500), err)
	}
	return described.OS, nil
}

// FetchGitHubRunner is the folder of GitHub's runner program for a Mac (githubrunner.Version), in programs, downloaded with
// download when it is not there and checked against githubrunner.MacDigest.
func FetchGitHubRunner(programs *runnerrelease.Cache, download runnerrelease.Download) func(ctx context.Context) (string, error) {
	return func(ctx context.Context) (string, error) {
		return programs.FetchGitHubRunner(ctx, githubrunner.Version, "darwin-arm64", githubrunner.MacDigest, download)
	}
}

// localVMs are the VMs tart holds, by name, with their state.
func (m *Machine) localVMs(ctx context.Context) (map[string]string, error) {
	listed, err := m.ownVMs(ctx)
	if err != nil {
		return nil, err
	}
	states := make(map[string]string, len(listed))
	for name, vm := range listed {
		states[name] = vm.State
	}
	return states, nil
}

// ownVM is a VM as tart lists it: its state, and what it uses of the disk in GB.
type ownVM struct {
	Name, State string
	Size        int
}

// ownVMs are the VMs tart holds, by name.
func (m *Machine) ownVMs(ctx context.Context) (map[string]ownVM, error) {
	output, err := m.Run.Run(ctx, nil, m.Tart, "list", "--source", "local", "--format", "json")
	if err != nil {
		return nil, err
	}
	var listed []ownVM
	if err := json.Unmarshal([]byte(strings.TrimSpace(output)), &listed); err != nil {
		return nil, fmt.Errorf("tart list answered %q: %w", tail(output, 500), err)
	}
	vms := map[string]ownVM{}
	for _, vm := range listed {
		vms[vm.Name] = vm
	}
	return vms, nil
}

// recordsDir holds the runners' records.
func (m *Machine) recordsDir() string { return filepath.Join(m.Dir, "job-vms", "runners") }

// keep writes runner id's record, under mu: whole or not at all.
func (m *Machine) keep(id string, kept record) error {
	if m.runners == nil {
		m.runners = map[string]record{}
	}
	m.runners[id] = kept
	data, _ := json.Marshal(kept)
	if err := writeWhole(filepath.Join(m.recordsDir(), id+".json"), data); err != nil {
		return fmt.Errorf("the record of runner %s: %w", id, err)
	}
	return nil
}

// writeWhole writes data to path through a file beside it, moved over it: a reader finds the old or the new, whole.
func writeWhole(path string, data []byte) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	if err := os.WriteFile(path+".new", data, 0o600); err != nil {
		return err
	}
	return os.Rename(path+".new", path)
}

// forget removes runner id's record, under mu, and tells a start that waits for a slot.
func (m *Machine) forget(id string) error {
	delete(m.runners, id)
	delete(m.unjudged, id)
	m.notify()
	if err := os.Remove(filepath.Join(m.recordsDir(), id+".json")); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("the record of runner %s: %w", id, err)
	}
	return nil
}

// SettingsChanged tells a start that waits for a slot that Symphony said other settings of the job VM (Settings answers
// them already): one more slot is taken at once, not at the next removal.
func (m *Machine) SettingsChanged() {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.notify()
}

// notify tells, under mu, whoever waits on changed that a runner was forgotten, the job VM went or its settings changed.
func (m *Machine) notify() {
	if m.changed != nil {
		close(m.changed)
	}
	m.changed = make(chan struct{})
}

// changes is, under mu, what closes at the next notify.
func (m *Machine) changes() <-chan struct{} {
	if m.changed == nil {
		m.changed = make(chan struct{})
	}
	return m.changed
}

// waitFor tells the test what a start waits for (waiting), then waits for changed or the end of ctx.
func (m *Machine) waitFor(ctx context.Context, what string, changed <-chan struct{}) error {
	if m.waiting != nil {
		m.waiting(what)
	}
	select {
	case <-changed:
		return nil
	case <-ctx.Done():
		return fmt.Errorf("the start waited for %s and stopped: %w", what, ctx.Err())
	}
}

// The states of a job VM, as the Mac's record of it says them. Each is written before the action it permits:
//
//   - making: before the clone. It permits the clone, the VM's start and its checks; no runner.
//   - ready: once its checks passed (readyVM, the fence's among them). It permits runners.
//   - spent: before the runner whose removal, launch or job spent it is forgotten. It permits the runners in it to end,
//     no new one, and its deletion once none is left.
//   - deleting: before anything of it is stopped. It permits its deletion only, tried until it is done.
//
// An agent that starts takes on a VM whose record says ready or spent, as that; any other is deleted.
const (
	stateMaking   = "making"
	stateReady    = "ready"
	stateSpent    = "spent"
	stateDeleting = "deleting"
)

// vmRecord is the Mac's own record of a job VM (<Dir>/job-vms/<name>.json), which is its state: its repository, where
// it stands (State), the job copy it was cloned from, why it is spent or being deleted, whether a job whose code was not
// its repository's ran in it (its cache disk then goes with it) and the runners that had a slot in it.
type vmRecord struct {
	Repository string   `json:"repository"`
	State      string   `json:"state"`
	Copy       string   `json:"copy"`
	Why        string   `json:"why,omitempty"`
	Untrusted  bool     `json:"untrusted,omitempty"`
	Runners    []string `json:"runners,omitempty"`
	// Starting: a VM still making was cloned, and starts.
	Starting bool `json:"starting,omitempty"`
	making
}

func (m *Machine) vmRecordPath(name string) string { return filepath.Join(m.vmFolder(), name+".json") }

func (m *Machine) writeVMRecord(name string, kept vmRecord) error {
	data, _ := json.Marshal(kept)
	if err := writeWhole(m.vmRecordPath(name), data); err != nil {
		return fmt.Errorf("the record of the job VM %s: %w", name, err)
	}
	return nil
}

// readVMRecord is the Mac's record of job VM name; found is false when there is none, or none that could be read.
func (m *Machine) readVMRecord(name string) (kept vmRecord, found bool) {
	data, err := os.ReadFile(m.vmRecordPath(name))
	if err != nil || json.Unmarshal(data, &kept) != nil {
		return vmRecord{}, false
	}
	return kept, true
}

// recordedVMs are the names of the job VMs the Mac holds a record of, read or not.
func (m *Machine) recordedVMs() ([]string, error) {
	entries, err := os.ReadDir(m.vmFolder())
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("the job VMs' records: %w", err)
	}
	var names []string
	for _, entry := range entries {
		if name, isRecord := strings.CutSuffix(entry.Name(), ".json"); isRecord && strings.HasPrefix(name, NamePrefix) && !entry.IsDir() {
			names = append(names, name)
		}
	}
	return names, nil
}

// spend has job VM vm take no new runner and go once none of its runners is left, why saying why; untrusted has its
// repository's cache disk go with it too. The Mac's record says so before the caller relies on it. Once vm is no longer
// the job VM it goes already, and nothing is done: spent is false then.
func (m *Machine) spend(vm *jobVM, why string, untrusted bool) (spent bool, err error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.vm != vm {
		return false, nil
	}
	if vm.spent == "" {
		vm.spent = why
	}
	vm.untrusted = vm.untrusted || untrusted
	m.notify()
	return true, m.writeVMRecord(vm.name, vm.record())
}

// pastRunners is how many runners that left a job VM the Mac remembers the repository of.
const pastRunners = 64

// pastRunner is a runner that left its job VM, removed whole or gone with the VM, and its repository.
type pastRunner struct {
	ID         string `json:"id"`
	Repository string `json:"repository"`
}

// pastPath is the Mac's record of the last pastRunners runners that left a job VM: a job VM's own record names only
// the runners in it, so it stays as small as its slots, and Symphony's word that a runner's job ran code that was not
// its repository's (Distrust) may come once the runner was removed, or its VM deleted.
func (m *Machine) pastPath() string { return filepath.Join(m.vmFolder(), "past-runners.json") }

// readPast are the runners that left a job VM, the latest last; none when the record is not there or cannot be read.
func (m *Machine) readPast() []pastRunner {
	var past []pastRunner
	if data, err := os.ReadFile(m.pastPath()); err != nil || json.Unmarshal(data, &past) != nil {
		return nil
	}
	return past
}

// remember keeps runners ids of repository as having left a job VM, the last pastRunners of all.
func (m *Machine) remember(repository string, ids ...string) error {
	m.past.Lock()
	defer m.past.Unlock()
	past := slices.DeleteFunc(m.readPast(), func(runner pastRunner) bool { return slices.Contains(ids, runner.ID) })
	for _, id := range ids {
		past = append(past, pastRunner{ID: id, Repository: repository})
	}
	past = past[max(0, len(past)-pastRunners):]
	data, _ := json.Marshal(past)
	if err := writeWhole(m.pastPath(), data); err != nil {
		return fmt.Errorf("the record of the runners that left a job VM: %w", err)
	}
	return nil
}

// forgetPast drops what is remembered of repository's past runners, once its cache disk was deleted: they ran on a disk
// that is no more, so Symphony's word of one of them, which it says again at each look until the runner ended, says
// nothing of the repository's next job VM and its new disk.
func (m *Machine) forgetPast(repository string) error {
	m.past.Lock()
	defer m.past.Unlock()
	past := slices.DeleteFunc(m.readPast(), func(runner pastRunner) bool { return runner.Repository == repository })
	data, _ := json.Marshal(past)
	if err := writeWhole(m.pastPath(), data); err != nil {
		return fmt.Errorf("the record of the runners that left a job VM: %w", err)
	}
	return nil
}

// left notes, under mu, that runner id left job VM vm by a removal that left nothing of it: it is remembered as a past
// runner of the repository's, and the VM's record no longer names it. One that could not be remembered stays named.
func (m *Machine) left(vm *jobVM, id string) {
	if m.vm != vm || !slices.Contains(vm.had, id) {
		return
	}
	if err := m.remember(vm.repository, id); err != nil {
		m.logf("%v", err)
		return
	}
	vm.had = slices.DeleteFunc(slices.Clone(vm.had), func(had string) bool { return had == id })
	if err := m.writeVMRecord(vm.name, vm.record()); err != nil {
		m.logf("%v", err)
	}
}

// Distrust is githubrunner.Distrusting: runner id's job ran code that is not its repository's (a fork's job GitHub gave
// the runner before Symphony stopped it). The job was an administrator in its job VM, so nothing of the VM is trusted
// any more: it is spent, and the repository's cache disk, which the job could write to, goes with it. Its other runners
// that took no job yet are stopped and forgotten at once (stopIdle), so that none takes a job of the repository in it;
// one that runs a job runs it to its end.
//
// The VM may no longer be the job VM by then (the runner was removed, the VM deleted or lost, another made): what the
// Mac's records say of the runner names its repository (repositoryOf), and what is done is what is true of the
// repository's cache disk now (distrustCache). A runner the Mac's records say nothing of changed nothing here.
func (m *Machine) Distrust(ctx context.Context, id string) error {
	if err := m.recover(ctx); err != nil {
		return err
	}
	m.mu.Lock()
	vm := m.vm
	in := vm != nil && slices.Contains(vm.had, id)
	m.mu.Unlock()
	repository := ""
	if in {
		why := "GitHub runner " + id + " ran a job whose code is not its repository's in it"
		spent, err := m.spend(vm, why, true)
		if err != nil {
			return fmt.Errorf("The job VM %s, in which GitHub runner %s ran code that is not its repository's, could not be recorded as spent: %w", vm.name, id, err)
		}
		if spent {
			return m.distrusted(ctx, vm, id, why)
		}
		// It went between the two looks (settle, lostVM or ensureVM took it): its cache disk is still to go.
		repository = vm.repository
	}
	if repository == "" {
		repository = m.repositoryOf(id)
	}
	if repository == "" {
		m.logf("GitHub runner %s, whose job ran code that is not its repository's, had no slot in a job VM this Mac knows of: nothing is spent", id)
		return nil
	}
	return m.distrustCache(ctx, id, repository)
}

// distrusted is the end of Distrust for job VM vm, now spent for why: its runners that took no job are stopped, and
// it is deleted here when none is left.
func (m *Machine) distrusted(ctx context.Context, vm *jobVM, id, why string) error {
	m.logf("the job VM %s takes no new runner, and goes with its cache disk once none of its runners is left: %s", vm.name, why)
	err := m.stopIdle(ctx, vm, id)
	m.settle(ctx)
	return err
}

// repositoryOf is the repository of runner id as the Mac's records say it, "" when none says it had a slot in a job
// VM: its own record, a job VM's (one whose deletion failed among them), or the runners that left a job VM.
func (m *Machine) repositoryOf(id string) string {
	m.mu.Lock()
	kept, held := m.runners[id]
	m.mu.Unlock()
	if held && kept.Slot > 0 {
		return kept.Repository
	}
	names, _ := m.recordedVMs()
	for _, name := range names {
		if vm, found := m.readVMRecord(name); found && slices.Contains(vm.Runners, id) && repositoryForm.MatchString(vm.Repository) {
			return vm.Repository
		}
	}
	past := m.readPast()
	for at := len(past) - 1; at >= 0; at-- {
		if past[at].ID == id && repositoryForm.MatchString(past[at].Repository) {
			return past[at].Repository
		}
	}
	return ""
}

// distrustCache has repository's cache disk, which a job of runner id whose code was not the repository's could write
// to, go, when the VM the runner ran in is no longer the job VM that Distrust found. With the lifecycle held, so that no
// job VM is made or deleted meanwhile: the repository's job VM that is there mounts the disk and is spent as not
// trusted; one that is being deleted, or whose deletion failed, is recorded so, and its deletion takes the disk; with
// neither, the disk is deleted here.
func (m *Machine) distrustCache(ctx context.Context, id, repository string) error {
	if !m.lifecycle.TryLock() {
		if m.waiting != nil {
			m.waiting("the job VM's making or deletion")
		}
		m.lifecycle.Lock()
	}
	m.mu.Lock()
	vm := m.vm
	m.mu.Unlock()
	name := NamePrefix + repository
	if vm != nil && vm.repository == repository {
		why := "GitHub runner " + id + " ran a job whose code is not its repository's, which could write to its cache disk"
		_, err := m.spend(vm, why, true)
		m.lifecycle.Unlock()
		if err != nil {
			return fmt.Errorf("The job VM %s, whose cache disk GitHub runner %s's job could write to with code that is not its repository's, could not be recorded as spent: %w", name, id, err)
		}
		return m.distrusted(ctx, vm, id, why)
	}
	if kept, found := m.readVMRecord(name); found {
		kept.Untrusted = true
		err := m.writeVMRecord(name, kept)
		m.lifecycle.Unlock()
		if err != nil {
			return fmt.Errorf("The job VM %s, in which GitHub runner %s ran code that is not its repository's, is being deleted, and could not be recorded as not trusted, so %s's cache disk is kept: %w", name, id, repository, err)
		}
		m.logf("the job VM %s, in which GitHub runner %s ran code that is not its repository's, is being deleted already: %s's cache disk goes with it", name, id, repository)
		m.settle(ctx)
		return nil
	}
	err := removeIfThere(m.cacheDisk(repository))
	if err == nil {
		err = m.forgetPast(repository)
	}
	m.lifecycle.Unlock()
	if err != nil {
		return fmt.Errorf("The cache disk of %s, which GitHub runner %s's job could write to with code that is not its repository's, could not be deleted: %w", repository, id, err)
	}
	m.logf("GitHub runner %s ran code that is not its repository's in a job VM of %s that is gone: %s's cache disk was deleted", id, repository, repository)
	return nil
}

// stopIdle stops and forgets the runners of job VM vm, which a job whose code was not its repository's ran in, that
// took no job yet, as the VM's listing says: each would take a job of the repository in that VM. Runner except, the one
// that ran the job, is its caller's to remove; one whose launch goes on is stopped by its own start, which ends then
// (Start). Whether a runner took a job is the VM's word, which that job could forge: Symphony, which knows from GitHub
// which runner has a job, stops those it knows free itself.
func (m *Machine) stopIdle(ctx context.Context, vm *jobVM, except string) error {
	m.mu.Lock()
	var others []string
	for id, kept := range m.runners {
		if id != except && kept.in(vm) && !m.launching[id] && !m.removing[id] {
			others = append(others, id)
		}
	}
	m.mu.Unlock()
	if len(others) == 0 {
		return nil
	}
	slices.Sort(others)
	m.forgetListed()
	inside, err := m.readRunners(ctx, vm)
	if err != nil {
		return fmt.Errorf("The runners of the job VM %s could not be read, so those that took no job yet were not stopped: %w", vm.name, err)
	}
	var failures []error
	for _, id := range others {
		if state := inside[id]; state.tookJob || githubrunner.SaysItTookAJob(state.printed) {
			continue
		}
		if err := m.Remove(ctx, id); err != nil {
			failures = append(failures, fmt.Errorf("GitHub runner %s, which took no job yet, could not be stopped in the job VM %s: %w", id, vm.name, err))
			continue
		}
		m.logf("stopped GitHub runner %s, which had taken no job: its job VM %s ran code that is not its repository's", id, vm.name)
	}
	return errors.Join(failures...)
}

// Keep is what Symphony's answer at said of the job VMs to keep (job_vm_keep): the repositories whose job VM this Mac
// keeps while none of its runners is left. A Symphony that says nothing of it (nil) keeps none: the job VM then goes with
// its last runner, as before. An answer moves the job VM that is no longer kept out (settle).
func (m *Machine) Keep(repositories []string, at time.Time) {
	m.mu.Lock()
	m.keeping = keeping{answered: true, at: at, repositories: map[string]bool{}}
	for _, repository := range repositories {
		m.keeping.repositories[repository] = true
	}
	ctx := m.background
	m.mu.Unlock()
	if ctx == nil {
		ctx = context.Background()
	}
	m.settle(ctx)
}

// settle deletes the job VM when it is to go (goes), and tries again every deletion that failed: it is left to the next
// look while a start or a deletion holds the VM's lifecycle, as that one decides it then.
func (m *Machine) settle(ctx context.Context) {
	if !m.lifecycle.TryLock() {
		return
	}
	defer m.lifecycle.Unlock()
	m.retryDeletions(ctx)
	m.takeOut(ctx, m.goes)
}

// takeOut deletes the job VM, with the lifecycle held, when goes, asked under mu, says why it goes ("" when it stays), and
// says whether it is gone.
func (m *Machine) takeOut(ctx context.Context, goes func(vm *jobVM) string) bool {
	m.mu.Lock()
	vm := m.vm
	why := goes(vm)
	if why != "" {
		m.vm = nil
		m.notify()
	}
	m.mu.Unlock()
	if why == "" {
		return false
	}
	m.forgetListed()
	if err := m.discard(context.WithoutCancel(ctx), vm.name, why); err != nil {
		m.logf("the job VM %s goes (%s), and could not be deleted; it is tried again at the next look: %v", vm.name, why, err)
		return false
	}
	m.logf("deleted the job VM %s: %s", vm.name, why)
	return true
}

// discard deletes job VM name for good, why saying why, with the lifecycle held: the Mac's record says it is being
// deleted before anything of it is stopped, and one that could not be deleted stays recorded so (leftover), to be tried
// again at the next settle, start and agent's start.
func (m *Machine) discard(ctx context.Context, name, why string) error {
	kept, _ := m.readVMRecord(name)
	if kept.Repository == "" {
		kept.Repository = strings.TrimPrefix(name, NamePrefix)
	}
	passedItsChecks := kept.State == stateReady || kept.State == stateSpent
	if kept.State != stateDeleting {
		kept.Since = m.timeNow()
	}
	kept.State, kept.Why = stateDeleting, why
	noted := m.writeVMRecord(name, kept)
	m.tellChanged()
	defer m.tellChanged()
	m.leaveUsage(name)
	if passedItsChecks {
		m.keepDiagnostics(ctx, name)
	}
	err := m.destroy(ctx, name)
	if err != nil {
		err = errors.Join(err, noted)
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if err == nil {
		delete(m.leftover, name)
		return nil
	}
	if m.leftover == nil {
		m.leftover = map[string]leftover{}
	}
	m.leftover[name] = leftover{why: why, failure: err}
	return err
}

// retryDeletions tries again, with the lifecycle held, every deletion that failed. One that fails again is logged when
// it fails another way than before.
func (m *Machine) retryDeletions(ctx context.Context) {
	m.mu.Lock()
	left := maps.Clone(m.leftover)
	m.mu.Unlock()
	for _, name := range slices.Sorted(maps.Keys(left)) {
		before := left[name]
		err := m.discard(context.WithoutCancel(ctx), name, before.why)
		switch {
		case err == nil:
			m.logf("deleted the job VM %s, at another try: %s", name, before.why)
		case before.failure == nil || err.Error() != before.failure.Error():
			m.logf("the job VM %s (%s) could again not be deleted: %v", name, before.why, err)
		}
	}
}

// goes is, under mu, why job VM vm is to go now, "" while it stays. One no runner starts in any more (spent, or cloned
// from a job copy that is no longer this agent's) goes once none of its runners is left in it. Any other stays while a
// runner of its repository is in it or starts, and, with none, while Symphony's latest answer names its repository;
// before Symphony's first answer since the agent's start, it stays. With no answer for KeepFor, whether one came since
// the start or not, it goes.
func (m *Machine) goes(vm *jobVM) string {
	if vm == nil {
		return ""
	}
	inVM, starting := false, false
	for _, kept := range m.runners {
		if kept.Repository == vm.repository && kept.Lost == "" {
			inVM, starting = inVM || kept.Slot > 0, starting || kept.Slot == 0
		}
	}
	since := m.keeping.at
	if !m.keeping.answered {
		since = m.started
	}
	switch {
	case inVM:
		return ""
	case vm.unusable() != "":
		return vm.unusable() + ", and none of its runners is left"
	case starting:
		return ""
	case m.KeepFor > 0 && m.now().Sub(since) > m.KeepFor:
		return fmt.Sprintf("Symphony did not answer for %s, and none of its runners is left", m.KeepFor)
	case !m.keeping.answered, m.keeping.repositories[vm.repository]:
		return ""
	}
	return "Symphony keeps no job VM of " + vm.repository + ", and none of its runners is left"
}

// readRecords are the runners' records an earlier agent kept.
func (m *Machine) readRecords() (map[string]record, error) {
	entries, err := os.ReadDir(m.recordsDir())
	if errors.Is(err, os.ErrNotExist) {
		return map[string]record{}, nil
	}
	if err != nil {
		return nil, fmt.Errorf("the runners' records: %w", err)
	}
	records := map[string]record{}
	for _, entry := range entries {
		id, isRecord := strings.CutSuffix(entry.Name(), ".json")
		if !isRecord {
			continue
		}
		var kept record
		data, err := os.ReadFile(filepath.Join(m.recordsDir(), entry.Name()))
		if err == nil {
			err = json.Unmarshal(data, &kept)
		}
		if err != nil || !repositoryForm.MatchString(kept.Repository) {
			// A record cut short as it was written: its runner never started in a VM, and is reported cut short.
			m.logf("the record of GitHub runner %s could not be read (%v): it is reported as cut short", id, err)
			kept = record{}
		}
		records[id] = kept
	}
	return records, nil
}

func (m *Machine) logf(format string, args ...any) {
	if m.Log != nil {
		m.Log.Printf(format, args...)
	}
}

var _ githubrunner.Machine = (*Machine)(nil)
var _ githubrunner.Distrusting = (*Machine)(nil)
