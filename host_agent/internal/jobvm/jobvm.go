// Package jobvm runs a Mac's GitHub jobs in a job VM of their repository's (githubrunner.Machine), which the Mac's own
// agent (`symphony-agent -machine`) owns beside its host VMs:
//
//   - a job VM is a tart VM cloned from the job copy (jobcopy.go), named NamePrefix and the repository's key: the job
//     copy, made once from the set-up's copy, holds all a job VM has, so nothing is set in it at its start; it is made
//     when a runner of the repository starts and none is there;
//   - Symphony decides when it goes, not its last runner (Keep, settle): one with no runner left stays while Symphony's
//     latest answer names its repository, and goes when it does not, or when Symphony did not answer for KeepFor. One
//     that cannot be trusted or cleaned goes at once (lostVM, spent): deleting the VM is the clean-up that always works;
//   - nothing the VM says is trusted beyond what it is: a job is an administrator in it. What is read from it is bounded
//     and checked as the small value it must be, and never goes into a command line on the Mac; a VM is taken on at the
//     agent's start only when the Mac's own record says it passed its checks, with the runners the Mac recorded;
//   - it runs behind softnet's fence: it reaches the internet and not the Mac (fenceFlags), which is checked from inside
//     it at every start before any runner starts (checkFence);
//   - a cache disk of the repository's, a raw image on the Mac formatted on the Mac (cache.go), outlives it and is
//     mounted in it at CacheVolume;
//   - in it, the desktop user, an administrator logged in at boot, runs up to Settings.Slots runners at once, each a
//     launchd job of its desktop session whose program is JobStarter, which holds the screen grants; a runner's removal
//     ends every process its job left (runners.go);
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
	"net"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/githubrunner"
	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
	"github.com/tonypine/symphony/host_agent/internal/tart"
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
	// DesktopUser is who runs the runners in a job VM: the set-up copy's desktop user (macuser.DesktopUser), which the job
	// copy logs in at boot and makes an administrator.
	DesktopUser = "symphony-desktop"
	// agentProgram is the host agent the set-up left in the copy, whose desktop-user logs the desktop user in at boot.
	agentProgram = "/opt/symphony/symphony-agent"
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
	// agent's start.
	GuestWait, RecoverWait time.Duration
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

	// recovery looks, once, for what an earlier agent left (Recover); background is the agent's life, which the job
	// copy is made in; started is when this machine began, which KeepFor counts from until Symphony answers.
	recovery   sync.Once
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
	// listing is held while the VM's runners are read; listed is the last reading, which ListFor long stands for a new one.
	listing sync.Mutex
	listed  struct {
		vm      *jobVM
		at      time.Time
		runners map[string]inVM
	}

	mu sync.Mutex
	// vm is the job VM, nil while there is none ready. runners are the runners the Mac holds, by id, with their
	// repository and slot; lost says why of those whose VM went without them; removing are those whose removal goes on.
	vm       *jobVM
	runners  map[string]record
	lost     map[string]string
	removing map[string]bool
	// keeping is what Symphony's latest answer said of the job VMs to keep (Keep).
	keeping keeping
	// changed is closed, and made again, whenever a runner is forgotten or the job VM goes: a start that waits for a slot
	// or for a spent VM's end looks again then.
	changed chan struct{}
}

// keeping is what Symphony last said of the job VMs to keep: whether it answered since the agent's start, when, and the
// repositories it names (none from a Symphony before job_vm_keep: each job VM then goes with its last runner).
type keeping struct {
	answered     bool
	at           time.Time
	repositories map[string]bool
}

// jobVM is the job VM: its repository, and its desktop user's uid. spent is set once a removal left a process in it: no
// runner starts in it any more, and it goes once none of its runners is left. silentSince is when its guest last stopped
// answering, zero while it answers.
type jobVM struct {
	name, repository string
	uid              string
	spent            bool
	silentSince      time.Time
}

// jobsFolder is the desktop user's folder of GitHub's program, the slots and the runners in a job VM; the job copy holds
// the program in it.
const jobsFolder = "/Users/" + DesktopUser + "/symphony-jobs"

// jobs is the folder of the runners in the VM.
func (v *jobVM) jobs() string { return jobsFolder }

// record is a runner as the Mac keeps it (<Dir>/job-vms/runners/<id>.json): its repository, and its slot once it has
// one.
type record struct {
	Repository string `json:"repository"`
	Slot       int    `json:"slot"`
}

// New is the Mac's job VMs, cloned from the job copy of the set-up's copy of image (jobcopy.go) by tart at tartPath,
// their files under dir.
func New(dir, tartPath, image string, logger *log.Logger) *Machine {
	agent, err := os.Executable()
	if err != nil {
		logger.Printf("the agent's own program: %v; this Mac cannot make its job VM's copy", err)
	}
	return &Machine{
		AgentProgram: agent, CopyRetry: 10 * time.Minute, Now: time.Now,
		Tart: tartPath, Launchctl: "/bin/launchctl", Hdiutil: "/usr/bin/hdiutil", Diskutil: "/usr/sbin/diskutil",
		Image: image, Dir: dir, UID: os.Getuid(), Path: os.Getenv("PATH"), Run: Exec{},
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

// Ready is githubrunner.Machine: one answer for the whole Mac. It is nil while a job VM is there that a runner can start
// in (not spent): a start for its repository needs nothing else, and one for another repository is refused by Start, with
// why. Else it is nil when tart, softnet's fence and the job copy are there, and a macOS VM can start. A Mac with the
// set-up's copy and no job copy starts making it, beside (jobcopy.go); one with no fence installed starts fetching it,
// beside, for a person to install (fence.go).
func (m *Machine) Ready(ctx context.Context) error {
	m.recover(ctx)
	m.settle(ctx)
	m.mu.Lock()
	healthy := m.vm != nil && !m.vm.spent
	m.mu.Unlock()
	if healthy {
		return nil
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
	if _, ok := vms[tart.CopyName(m.Image)]; !ok {
		return errors.New("This Mac has no set-up copy of a VM yet.")
	}
	full, err := m.twoMacOSRunning(ctx, vms, false)
	if err != nil {
		return fmt.Errorf("This Mac's VMs could not be read: %w", err)
	}
	if full {
		return errors.New(twoMacOSVMs)
	}
	return m.jobCopyReady(vms)
}

// twoMacOSVMs is why no job VM, nor the job copy's VM, can start: macOS runs two macOS VMs at once, and tart's own error
// says less.
const twoMacOSVMs = "This Mac already runs two macOS VMs."

// twoMacOSRunning is whether two macOS VMs run that are not the job copy's VM, nor, unless withJobVM, the job VM: Ready
// counts the job VM out, as a start for its repository needs no other VM and one for another repository is refused
// before tart; the job copy's making counts it in, as its VM is one more.
func (m *Machine) twoMacOSRunning(ctx context.Context, vms map[string]string, withJobVM bool) (bool, error) {
	running := 0
	for name, state := range vms {
		if state != "running" || !withJobVM && strings.HasPrefix(name, NamePrefix) || name == copyMakingName {
			continue
		}
		system, err := m.vmSystem(ctx, name)
		if err != nil {
			return false, err
		}
		if system == "darwin" {
			running++
		}
	}
	return running >= 2, nil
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
	output, err := m.Run.Run(ctx, nil, m.Tart, "list", "--source", "local", "--format", "json")
	if err != nil {
		return nil, err
	}
	var listed []struct{ Name, State string }
	if err := json.Unmarshal([]byte(strings.TrimSpace(output)), &listed); err != nil {
		return nil, fmt.Errorf("tart list answered %q: %w", tail(output, 500), err)
	}
	vms := map[string]string{}
	for _, vm := range listed {
		vms[vm.Name] = vm.State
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
	delete(m.lost, id)
	m.notify()
	if err := os.Remove(filepath.Join(m.recordsDir(), id+".json")); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("the record of runner %s: %w", id, err)
	}
	return nil
}

// notify tells, under mu, whoever waits on changed that a runner was forgotten or the job VM went.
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

// vmRecord is the Mac's own record of a job VM (<Dir>/job-vms/<name>.json): its repository, and whether it passed its
// checks (readyVM, the fence's among them). The agent's start takes on no job VM without one that says so.
type vmRecord struct {
	Repository string `json:"repository"`
	Ready      bool   `json:"ready"`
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

// settle deletes the job VM when it is to go (goes): it is left to the next look while a start or a deletion holds the
// VM's lifecycle, as that one decides it then.
func (m *Machine) settle(ctx context.Context) {
	if !m.lifecycle.TryLock() {
		return
	}
	defer m.lifecycle.Unlock()
	m.mu.Lock()
	vm := m.vm
	why := m.goes(vm)
	if why != "" {
		m.vm = nil
		m.notify()
	}
	m.mu.Unlock()
	if why == "" {
		return
	}
	if err := m.destroy(context.WithoutCancel(ctx), vm.name); err != nil {
		m.logf("the job VM %s goes (%s), and could not be deleted: %v", vm.name, why, err)
		return
	}
	m.logf("deleted the job VM %s: %s", vm.name, why)
}

// goes is, under mu, why job VM vm is to go now, "" while it stays. A spent one goes once none of its runners is left in
// it. Any other stays while a runner of its repository is in it or starts, and, with none, while Symphony's latest
// answer names its repository; before Symphony's first answer since the agent's start, it stays. With no answer for
// KeepFor, whether one came since the start or not, it goes.
func (m *Machine) goes(vm *jobVM) string {
	if vm == nil {
		return ""
	}
	inVM, starting := false, false
	for _, kept := range m.runners {
		if kept.Repository == vm.repository {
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
	case vm.spent:
		return "a removal left a process in it, and none of its runners is left"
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
