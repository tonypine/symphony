// Package jobvm runs a Mac's GitHub jobs in a job VM of their repository's (githubrunner.Machine), which the Mac's own
// agent (`symphony-agent -machine`) owns beside its host VMs:
//
//   - a job VM is a tart VM cloned from the job copy (jobcopy.go), named NamePrefix and the repository's key: the job
//     copy, made once from the set-up's copy, holds all a job VM has, so nothing is set in it at its start; it is made
//     when a runner of the repository starts and none is there, and stopped and deleted at once when the repository's
//     last runner is removed;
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

	// recovery looks, once, for what an earlier agent left (Recover); background is the agent's life, which the job
	// copy is made in.
	recovery   sync.Once
	background context.Context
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
	// repository and slot; lost says why of those whose VM went without them.
	vm      *jobVM
	runners map[string]record
	lost    map[string]string
}

// jobVM is the job VM: its repository, and its desktop user's uid.
type jobVM struct {
	name, repository string
	uid              string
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
		Log:   logger,
	}
}

func (m *Machine) settings() Settings {
	if m.Settings == nil {
		return DefaultSettings
	}
	return m.Settings().normal()
}

// Ready is githubrunner.Machine: nil when tart, softnet's fence and the job copy are there, and a macOS VM can start. A
// Mac with the set-up's copy and no job copy starts making it, beside (jobcopy.go); one with no fence installed starts
// fetching it, beside, for a person to install (fence.go).
func (m *Machine) Ready(ctx context.Context) error {
	m.recover(ctx)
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
	full, err := m.twoMacOSRunning(ctx, vms)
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

// twoMacOSRunning is whether two macOS VMs run that are not the job VM or the job copy's VM: those are counted out, as a
// start for the job VM's repository needs no other, and one for another repository is refused before tart.
func (m *Machine) twoMacOSRunning(ctx context.Context, vms map[string]string) (bool, error) {
	running := 0
	for name, state := range vms {
		if state != "running" || strings.HasPrefix(name, NamePrefix) || name == copyMakingName {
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

// keep writes runner id's record, under mu.
func (m *Machine) keep(id string, kept record) error {
	if m.runners == nil {
		m.runners = map[string]record{}
	}
	m.runners[id] = kept
	if err := os.MkdirAll(m.recordsDir(), 0o700); err != nil {
		return fmt.Errorf("the runners' records: %w", err)
	}
	data, _ := json.Marshal(kept)
	if err := os.WriteFile(filepath.Join(m.recordsDir(), id+".json"), data, 0o600); err != nil {
		return fmt.Errorf("the record of runner %s: %w", id, err)
	}
	return nil
}

// forget removes runner id's record, under mu.
func (m *Machine) forget(id string) error {
	delete(m.runners, id)
	delete(m.lost, id)
	if err := os.Remove(filepath.Join(m.recordsDir(), id+".json")); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("the record of runner %s: %w", id, err)
	}
	return nil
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
