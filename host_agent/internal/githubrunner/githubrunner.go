// Package githubrunner runs GitHub's own runner program on a host VM: one for each job, gone once the job ended. Symphony
// says which to start and with what configuration, which works once (github_runner.start, then
// GET /agent/github_runners/:id/configuration); the host's reports say how each stands.
//
// What a job runs is a repository's own code with nothing of the host's: a container with a Docker of its own on Linux
// (Containers) on a Linux host VM, and a job VM of its repository on a Mac (package jobvm, run by the Mac's own agent). A
// runner outlives the agent: one that starts again finds those that run.
package githubrunner

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"maps"
	"regexp"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// The commands Symphony sends, and Version, GitHub's runner program: it brings itself up to date when GitHub asks for a later one.
const (
	StartType = "github_runner.start"
	StopType  = "github_runner.stop"
	Version   = "2.339.1"
)

// MacDigest is the SHA-256 of Version's macOS tarball. Linux has the image of it (Dockerfile).
const MacDigest = "7858ee3f0b31047857e4d2a5ab1858ac57dc585152033cc3c806434376826962"

// OutputBytes is how much of the end of what a runner printed a report carries.
const OutputBytes = 4000

// Start is what a runner starts with. Configuration is a secret: it goes to the runner's program alone, on no command
// line and in no log.
type Start struct {
	ID, Repository, Configuration string
	// MemoryMB is the most it may use, 0 for no limit, and GuaranteedMB what of the VM's memory is guaranteed to it, 0 for one
	// that does not share it with the runs. DiskGB is its disks (disks.go).
	MemoryMB     int
	GuaranteedMB int
	DiskGB       int
}

// Found is a runner on the host: Running, or ended with Status (0 for one that ended by itself, its job done) and the last it
// printed. TookJob is whether GitHub gave it a job (SaysItTookAJob). Disks are the job's own disks, of one that ended, and
// MemoryKill is what the system killed of it for memory, nil when nothing.
type Found struct {
	ID      string
	Running bool
	TookJob bool
	Status  int
	Why     string
	Output  string
	Disks   []manifest.GitHubRunnerDisk

	MemoryKill *manifest.GitHubRunnerMemoryKill
}

// Machine is where the host's system runs them.
type Machine interface {
	// Ready is nil when a runner can start, else why none can, in a person's words.
	Ready(ctx context.Context) error
	Start(ctx context.Context, start Start) error
	// List is every runner the host holds, until it is removed.
	List(ctx context.Context) ([]Found, error)
	// AwaitEnd returns once runner id, which runs, has ended: nil then, else why that is not known.
	AwaitEnd(ctx context.Context, id string) error
	// Remove ends a runner's processes, if any are left, and takes away all that was its alone.
	Remove(ctx context.Context, id string) error
}

// Distrusting is a Machine whose runners share what outlives each of them: a Mac's job VM and its repository's cache
// disk (package jobvm). Distrust tells it that runner id's job ran code that is not its repository's (Symphony's stop
// says so: "untrusted"), before the runner is removed, so that nothing the job left meets a later job. A Linux host's
// machine is none: a runner's container and its Docker are its own, and go with it.
type Distrusting interface {
	Distrust(ctx context.Context, id string) error
}

// Runners starts and ends the host's runners as Symphony asks.
type Runners struct {
	Machine Machine
	// Configure fetches a runner's configuration from Symphony (channel.Client.GitHubRunnerConfiguration).
	Configure func(ctx context.Context, id string) (string, error)
	// MemoryMB is the most memory a runner may use that does not share the VM's with the runs, and DiskGB the most disk.
	MemoryMB func() int
	DiskGB   func() int
	// ShareMemory, when set, has the VM's memory shared with runner id too, whose container is about to be made, and answers
	// what it works by; false when the jobs share none (sharedmemory.go).
	ShareMemory func(ctx context.Context, id string) (sandbox.MemoryShare, bool)
	// Changed asks for a report now.
	Changed func()
	Log     *log.Logger

	// atWork is what AtWork answers: the runners starting and running, kept by noteAtWork.
	atWork atomic.Pointer[[]string]
	// runningNow is what ListRunning answers, kept by noteAtWork too: nil until the machine's runners were listed once
	// (listed), as an agent that starts again finds those that run.
	runningNow atomic.Pointer[[]string]

	mu sync.Mutex
	// starting are those whose start goes on, ended what a report has to say of those that could not start or were ended for
	// memory, and stopped those
	// Symphony stopped, whose end is no breakdown. cancels ends a start that goes on, when Symphony stops its runner. removals
	// are those that go on. running are those known to run, from their start's end until their own is known, and awaited those
	// of them whose end is waited for. finished counts the starts that ended: a
	// listing read while one ended may not hold what it started (Handle).
	starting map[string]bool
	finished int
	cancels  map[string]context.CancelFunc
	ended    map[string]manifest.GitHubRunner
	stopped  map[string]bool
	removals map[string]*removal
	running  map[string]bool
	awaited  map[string]bool
	listed   bool
	updating bool
	ready    error
	readyAt  time.Time
	asked    bool
}

// readyFor is how long an answer of Ready holds.
const readyFor = time.Minute

// idForm is an id of Symphony's: it names folders, containers and accounts.
var idForm = regexp.MustCompile(`^[A-Za-z0-9_]{1,64}$`)

// repositoryForm is a repository's key, which names caches.
var repositoryForm = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$`)

// Handle carries out a command of Symphony's. A start is accepted at once and goes on beside the command stream, as its image may take minutes.
func (r *Runners) Handle(ctx context.Context, command commands.Command) error {
	// Untrusted is a stop's alone: the runner's job ran code that is not its repository's (a fork's), which GitHub gave
	// it before Symphony stopped it. A Symphony that says nothing of it says false.
	var asked struct {
		RunnerID   string `json:"runner_id"`
		Repository string `json:"repository"`
		Untrusted  bool   `json:"untrusted"`
	}
	if err := json.Unmarshal(command.Data, &asked); err != nil || !idForm.MatchString(asked.RunnerID) {
		return commands.Decline("the command names no GitHub runner")
	}
	if command.Type == StopType {
		return r.stop(ctx, asked.RunnerID, asked.Untrusted)
	}
	if !repositoryForm.MatchString(asked.Repository) {
		return commands.Decline("the command names no repository")
	}
	// Listed before the lock, as listing may take an exec into a VM: when a start ended meanwhile, the listing may miss the
	// runner it started, and it is read again. Symphony sends a start again while it waits for the runner, and a second
	// start of a runner that runs would end it.
	var found []Found
	for {
		r.mu.Lock()
		finished := r.finished
		r.mu.Unlock()
		var err error
		if found, err = r.Machine.List(ctx); err != nil {
			return err
		}
		r.mu.Lock()
		if r.finished == finished {
			break
		}
		r.mu.Unlock()
	}
	defer r.mu.Unlock()
	if r.updating {
		return fmt.Errorf("the agent is being updated")
	}
	if r.starting[asked.RunnerID] || holds(found, asked.RunnerID) {
		return nil
	}
	set(&r.starting, asked.RunnerID, true)
	r.noteAtWork()
	starting, cancel := context.WithCancel(ctx)
	set(&r.cancels, asked.RunnerID, cancel)
	go r.start(ctx, starting, asked.RunnerID, asked.Repository)
	return nil
}

func holds(found []Found, id string) bool {
	for _, runner := range found {
		if runner.ID == id {
			return true
		}
	}
	return false
}

// start carries a start out in ctx, which a stop of the runner ends; agentCtx is the agent's own, in which the runner's end is
// waited for.
func (r *Runners) start(agentCtx, ctx context.Context, id, repository string) {
	r.changed()
	err := r.Machine.Ready(ctx)
	if err == nil {
		// Asked for last: it works once, and a runner GitHub waits for and that never comes is in the way.
		start := Start{ID: id, Repository: repository, MemoryMB: r.MemoryMB(), DiskGB: r.DiskGB()}
		err = r.startConfigured(ctx, start)
	}
	// Whether it was stopped is read in the lock that ends the start: a stop after it finds no start and removes the runner
	// itself, and one before it is left to the start, which stays starting until the removal ended.
	r.mu.Lock()
	stopped := r.stopped[id]
	if stopped {
		r.mu.Unlock()
		// Symphony stopped it while it started: what the start made is taken away, and its end is no breakdown.
		err = r.removeStopped(ctx, id)
		r.mu.Lock()
	}
	if err == nil && !stopped {
		// In the lock that ends the start, not with the next report: a reading of the VM's use between them asks who is at work.
		r.awaitEnd(agentCtx, id)
	}
	delete(r.starting, id)
	r.noteAtWork()
	r.finished++
	r.cancels[id]()
	delete(r.cancels, id)
	if err != nil {
		set(&r.ended, id, manifest.GitHubRunner{ID: id, State: manifest.GitHubRunnerEnded, Why: "It could not start: " + err.Error()})
		r.Log.Printf("GitHub runner %s did not start: %v", id, err)
	}
	r.mu.Unlock()
	r.changed()
}

// Preparing is a Machine with something to fetch before its first runner, which may take minutes.
type Preparing interface {
	Prepare(ctx context.Context) error
}

func (r *Runners) startConfigured(ctx context.Context, start Start) error {
	if preparing, ok := r.Machine.(Preparing); ok {
		if err := preparing.Prepare(ctx); err != nil {
			return err
		}
	}
	configuration, err := r.Configure(ctx, start.ID)
	if err != nil {
		return fmt.Errorf("its configuration: %w", err)
	}
	start.Configuration = configuration
	// Last of all: what a runner is guaranteed is taken from the others.
	if r.ShareMemory != nil {
		if memory, shares := r.ShareMemory(ctx, start.ID); shares {
			start.MemoryMB, start.GuaranteedMB = memory.MostMB, memory.GuaranteedMB
		}
	}
	if err := r.Machine.Start(ctx, start); err != nil {
		if failure := r.remove(context.WithoutCancel(ctx), start.ID); failure != nil {
			r.Log.Printf("GitHub runner %s did not start, and what its start made could not be removed: %v", start.ID, failure)
		}
		return err
	}
	return nil
}

// removal is one that goes on: err is how it came out, once done is closed.
type removal struct {
	done chan struct{}
	err  error
}

// remove takes runner id away, once for all who ask meanwhile: the heartbeat's report and a pass's are taken side by side, and
// Symphony's stop or the memory watch may come then too. A second removal beside the first would end, as a process of the
// runner's account, what the first runs there to empty its work folder.
func (r *Runners) remove(ctx context.Context, id string) error {
	r.mu.Lock()
	if going := r.removals[id]; going != nil {
		r.mu.Unlock()
		select {
		case <-going.done:
			return going.err
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	going := &removal{done: make(chan struct{})}
	set(&r.removals, id, going)
	r.mu.Unlock()
	going.err = r.Machine.Remove(ctx, id)
	r.mu.Lock()
	if going.err == nil {
		delete(r.running, id)
		r.noteAtWork()
	}
	delete(r.removals, id)
	r.mu.Unlock()
	close(going.done)
	return going.err
}

// removeStopped takes away a runner Symphony stopped while it started.
func (r *Runners) removeStopped(ctx context.Context, id string) error {
	if err := r.remove(context.WithoutCancel(ctx), id); err != nil {
		return fmt.Errorf("it was stopped as it started, and could not be removed: %w", err)
	}
	r.mu.Lock()
	delete(r.stopped, id)
	r.mu.Unlock()
	return nil
}

// stop ends runner id as Symphony asked. untrusted: its job ran code that is not its repository's; a machine whose
// runners share what outlives them is told first (Distrusting), whatever becomes of the removal, and a telling that
// failed fails the stop, with why, beside the removal's own failure.
func (r *Runners) stop(ctx context.Context, id string, untrusted bool) error {
	var distrust error
	if machine, shares := r.Machine.(Distrusting); untrusted && shares {
		if distrust = machine.Distrust(ctx, id); distrust != nil {
			distrust = fmt.Errorf("GitHub runner %s ran code that is not its repository's, and its machine could not be told: %w", id, distrust)
			r.Log.Printf("%v", distrust)
		}
	}
	r.mu.Lock()
	set(&r.stopped, id, true)
	if r.starting[id] {
		// The start ends it once its machine answered: a removal now could come before what the start makes.
		r.cancels[id]()
		r.mu.Unlock()
		r.changed()
		return distrust
	}
	r.mu.Unlock()
	err := r.remove(ctx, id)
	r.changed()
	if distrust != nil {
		return errors.Join(distrust, err)
	}
	return err
}

func (r *Runners) changed() {
	if r.Changed != nil {
		r.Changed()
	}
}

// noPlace is a machine's error that says it is ready but for a free place (jobvm's, while two macOS VMs run).
type noPlace interface{ NoPlace() bool }

// Readiness is whether the host can run GitHub jobs, read at most once a minute.
func (r *Runners) Readiness(ctx context.Context) *manifest.GitHubRunnerReadiness {
	r.mu.Lock()
	defer r.mu.Unlock()
	if !r.asked || time.Since(r.readyAt) > readyFor {
		r.ready, r.readyAt, r.asked = r.Machine.Ready(ctx), time.Now(), true
	}
	if r.ready != nil {
		var place noPlace
		return &manifest.GitHubRunnerReadiness{Problem: r.ready.Error(), Full: errors.As(r.ready, &place) && place.NoPlace()}
	}
	return &manifest.GitHubRunnerReadiness{Ready: true}
}

// Reported is what a report says of the host's runners; nil when they can't be read, as Symphony takes a runner that a list
// leaves out for gone.
func (r *Runners) Reported(ctx context.Context) []manifest.GitHubRunner {
	reported, err := r.ReportedWithin(ctx, ctx)
	if err != nil {
		r.Log.Printf("%v", err)
	}
	return reported
}

// ReportedWithin is Reported with the list asked for within asking, while the end of each runner that is found is waited
// for with ctx, past the list. The error is why they can't be read.
func (r *Runners) ReportedWithin(ctx, asking context.Context) ([]manifest.GitHubRunner, error) {
	// Read after the starts: one that ends meanwhile is then found.
	r.mu.Lock()
	reported := []manifest.GitHubRunner{}
	for id := range r.starting {
		reported = append(reported, manifest.GitHubRunner{ID: id, State: manifest.GitHubRunnerStarting})
	}
	for _, runner := range r.ended {
		reported = append(reported, runner)
	}
	said, ran := maps.Clone(r.ended), maps.Clone(r.running)
	r.mu.Unlock()
	found, err := r.Machine.List(asking)
	if err != nil {
		return nil, fmt.Errorf("the GitHub runners could not be read: %w", err)
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	// One that ran before the listing and runs no longer in it ended, whether its end could be waited for or not.
	for id := range ran {
		if !slices.ContainsFunc(found, func(runner Found) bool { return runner.ID == id && runner.Running }) {
			delete(r.running, id)
		}
	}
	r.listed = true
	r.noteAtWork()
	for _, runner := range found {
		switch {
		case r.starting[runner.ID] || said[runner.ID].ID != "":
		case runner.Running:
			r.awaitEnd(ctx, runner.ID)
			reported = append(reported, manifest.GitHubRunner{ID: runner.ID, State: manifest.GitHubRunnerRunning, TookJob: runner.TookJob})
		default:
			runner = judge(runner)
			reported = append(reported, manifest.GitHubRunner{ID: runner.ID, State: manifest.GitHubRunnerEnded, TookJob: runner.TookJob, Broke: runner.Status != 0 && !r.stopped[runner.ID], Why: runner.Why, Output: runner.Output, Disks: runner.Disks, MemoryKill: runner.MemoryKill})
		}
	}
	return reported, nil
}

// AtWork are the runners that start or run, as the last report found them, with those that started and ended since.
func (r *Runners) AtWork() []string {
	if ids := r.atWork.Load(); ids != nil {
		return slices.Clone(*ids)
	}
	return []string{}
}

// noteAtWork keeps the runners at work for AtWork, which is asked while a VM's use is read and so never waits for r.mu:
// a readiness check holds it while a job VM goes, and the going VM waits for its reading to end. r.mu is held.
func (r *Runners) noteAtWork() {
	ids := map[string]bool{}
	maps.Copy(ids, r.starting)
	maps.Copy(ids, r.running)
	sorted := slices.Sorted(maps.Keys(ids))
	r.atWork.Store(&sorted)
	if r.listed {
		running := slices.Sorted(maps.Keys(r.running))
		r.runningNow.Store(&running)
	}
}

// awaitEnd has runner id's end reported at once, as its place is the next job's; r.mu is held. Every report asks, so one an
// earlier agent started is waited for too, and so is one whose wait failed: it is at work until a report finds that it ended.
func (r *Runners) awaitEnd(ctx context.Context, id string) {
	if r.awaited[id] {
		return
	}
	set(&r.awaited, id, true)
	set(&r.running, id, true)
	r.noteAtWork()
	go func() {
		err := r.Machine.AwaitEnd(ctx, id)
		r.mu.Lock()
		delete(r.awaited, id)
		if err == nil {
			delete(r.running, id)
		}
		r.noteAtWork()
		r.mu.Unlock()
		if err == nil {
			r.changed()
		} else if ctx.Err() == nil {
			r.Log.Printf("the end of GitHub runner %s could not be waited for: %v", id, err)
		}
	}()
}

// jobTaken is the line GitHub's runner program prints as it takes a job: "2026-12-18 20:37:50Z: Running job: build".
var jobTaken = regexp.MustCompile(`(?m)^(\S+ \S+Z: )?Running job: `)

// SaysItTookAJob is whether output, what a runner's program printed, says that GitHub gave it a job. What a job's steps print is
// not in it.
func SaysItTookAJob(output string) bool { return jobTaken.MatchString(output) }

// broken are what GitHub's run.sh prints when its program died or could not go on. run.sh itself ends with status 0 then.
var broken = []string{"exit with terminated error", "Exiting with unknown error code"}

func judge(ended Found) Found {
	for _, said := range broken {
		if ended.Status == 0 && strings.Contains(ended.Output, said) {
			ended.Status, ended.Why = 1, "GitHub's runner program stopped."
		}
	}
	return ended
}

// Taken is told that Symphony took a report that said said: what ended is removed.
func (r *Runners) Taken(ctx context.Context, said []manifest.GitHubRunner) {
	for _, runner := range said {
		if runner.State != manifest.GitHubRunnerEnded {
			continue
		}
		if err := r.remove(ctx, runner.ID); err != nil {
			r.Log.Printf("GitHub runner %s could not be removed: %v", runner.ID, err)
			continue
		}
		if kill := runner.MemoryKill; kill != nil {
			r.Log.Printf("GitHub runner %s ended: the system killed %d of its processes for memory; it was seen to use %d MB and was guaranteed %d MB", runner.ID, kill.Processes, kill.UsedMB, kill.GuaranteedMB)
		}
		if len(runner.Disks) > 0 {
			r.Log.Printf("GitHub runner %s ended: %s", runner.ID, describeDisks(runner.Disks))
		}
		r.mu.Lock()
		delete(r.ended, runner.ID)
		delete(r.stopped, runner.ID)
		r.mu.Unlock()
	}
}

// HoldForUpdate has no runner start until ReleaseUpdateHold; declined while one is here, as a job's VM is left as it is. A
// removal that goes on is waited for: Symphony asks for the update the moment it takes the last runner's end, which is
// when that runner is removed, and the agent's exit would cut the removal short.
func (r *Runners) HoldForUpdate(ctx context.Context) error {
	if err := r.awaitRemovals(ctx); err != nil {
		return err
	}
	found, err := r.Machine.List(ctx)
	if err != nil {
		return err
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, runner := range found {
		if runner.Running {
			return commands.Decline("a GitHub job is running")
		}
	}
	if len(r.starting) > 0 {
		return commands.Decline("a GitHub job is starting")
	}
	r.updating = true
	return nil
}

// awaitRemovals returns once the removals that go on now ended, however they came out: each says so itself.
func (r *Runners) awaitRemovals(ctx context.Context) error {
	r.mu.Lock()
	going := slices.Collect(maps.Values(r.removals))
	r.mu.Unlock()
	for _, removal := range going {
		select {
		case <-removal.done:
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	return nil
}

// ReleaseUpdateHold ends the hold of an update that failed.
func (r *Runners) ReleaseUpdateHold() {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.updating = false
}

func set[V any](of *map[string]V, id string, value V) {
	if *of == nil {
		*of = map[string]V{}
	}
	(*of)[id] = value
}
