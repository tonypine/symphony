package agent

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/capacity"
	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/machine"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// RunnerStartGrace is how long a started runner may take to answer on its control socket before
// its sandbox's health says it is gone: a driver starts the runner and returns before the runner
// binds its socket.
const RunnerStartGrace = 2 * time.Minute

// The command types of the host's command stream.
const (
	commandRunStart  = "run.start"
	commandRunStop   = "run.stop"
	commandRunRemove = "run.remove"
	commandAnswer    = "answer"
	commandRunSteer  = "run.steer"
	// commandQuestionEnded: a question the run waits on was withdrawn; nobody answers it now.
	commandQuestionEnded = "question.ended"
)

// isRunCommand is whether Runs carries out a command of this type.
func isRunCommand(kind string) bool {
	switch kind {
	case commandRunStart, commandRunStop, commandRunRemove, commandAnswer, commandRunSteer, commandQuestionEnded:
		return true
	}
	return false
}

// runTokenVariable is the variable the runner reads its run token from.
const runTokenVariable = "SYMPHONY_RUN_TOKEN"

// RunSecretSource answers the value of the secret name for run runID.
type RunSecretSource func(ctx context.Context, runID, name string) (string, error)

// Runs carries out the commands of the host's command stream on the host's sandboxes: run.start
// makes the run's sandbox (its ticket's, or one of its own for a pull request's run:
// sandbox.Spec.SandboxKey) and starts the run's runner in it, the release of the spec's runner tree
// fetched from Symphony into the host's runner cache first (Runners), run.stop stops the runner and
// keeps the sandbox, run.remove deletes the sandbox, and an answer and a run.steer (the Conductor's
// guidance) each go to the runner's control socket once.
//
// What it knows of its runs is in Dir, so it outlives the agent: runs/<run id> holds the run's
// sandbox key, started/<run id> marks a run whose runner was started (it is never started twice),
// tickets/<key> the sandbox's latest run, specs/<key> that run's spec (which holds no secret). The
// folder keeps its first name, "tickets", so an agent updated in place reads what it knew. A
// sandbox runs one runner at a time.
//
// A place is held by a run that is going (one the host reports as starting, or with its runner not gone), never by a
// sandbox's folder: a sandbox kept after its run ended or was stopped holds none (SandboxesWithGoingRun).
//
// Once a runner starts, the host keeps only what its sandboxes' latest runs use: the runner cache
// drops every other tree, and a driver that pulls images (sandbox.ImagePruner) every other run image.
type Runs struct {
	// Sandboxes is the driver of the host's kind; nil refuses every command.
	Sandboxes sandbox.Driver
	// Runners is the host's runner cache, which its driver starts runners from; DownloadRunner
	// fetches a release from Symphony into it.
	Runners        *runnerrelease.Cache
	DownloadRunner runnerrelease.Download
	// DownloadClaudeCode fetches a Claude Code version from Anthropic into the same cache
	// (runnerrelease.ClaudeCodeDownload).
	DownloadClaudeCode runnerrelease.Download
	// PinnedClaudeCode, when set, is the cache folder of the Claude Code Symphony pins
	// (ClaudeCodeKeeper.Folder), fetched ahead of the runs that will use it: the cache keeps it.
	PinnedClaudeCode func() string
	// PullCredential fetches from Symphony the credential of the pull a run's image needs, when
	// the host does not hold it (a driver that pulls images: sandbox.ImagePuller).
	PullCredential PullCredentialSource
	// PullRefused tells Symphony the registry refused the credential set at setAt
	// (channel.Client.RefuseImagePullCredential), so it holds the host's runs until a person
	// replaces it rather than hand it out again.
	PullRefused PullRefusedSink
	Secret      RunSecretSource
	Dir         string
	Log         *log.Logger
	// Changed, when set, is told a run's setup steps changed (setupsteps.go), so the host reports
	// them at once rather than at its next heartbeat.
	Changed func()
	// GitHubJobs, when set, are the GitHub jobs that share the host's memory with the runs (memory.go).
	GitHubJobs GitHubJobMemory
	// Now is the clock of the setup steps' times; nil is the system's.
	Now func() time.Time
	// BootID names the host's current boot, which a run's start is marked with; nil is the system's (machine.BootID).
	BootID func() string
	// AdapterFetchBound is how long the fetch of a run's browser adapter may take (fetchBrowserAdapter);
	// zero is five minutes.
	AdapterFetchBound time.Duration

	// restored is closed once Restore is over: no command is carried out before (Handle), as Restore would set up again
	// the sandbox of a run that started ahead of it. Start makes it with the Runs, before anything can hand it a
	// command; nil waits for no restore.
	restored chan struct{}

	mu sync.Mutex
	// answered are the questions whose answer reached their runner.
	answered map[string]bool
	// steered are the steers that reached their runner. It is held in memory only: after the agent
	// restarts, a steer Symphony sends again because its ack was lost reaches the runner again.
	steered map[string]bool

	// startingMu guards starting apart from mu, which a run.start holds while it works, so Reported
	// reads it without waiting.
	startingMu sync.Mutex
	// starting are the runs whose run.start is being carried out, each with its sandbox's key. It is held in memory
	// only: a run.start the agent's restart cut short was not acked, and Symphony sends it again to the
	// agent's next start.
	starting map[string]string
	// going are the sandboxes whose latest run is going, each with that run, guarded by startingMu: put when a run's
	// runner starts, taken out when the agent stops the run or removes its sandbox, and by each report's reading of the
	// runners (Reported), which is how a runner that ended by itself leaves it. goingRead says a report's reading filled
	// it since the agent started; goingChanges counts the puts and takes of commands, so a reading taken before one
	// does not undo it.
	going        map[string]string
	goingRead    bool
	goingChanges int
	// divisionMu guards division, how the host's runs and GitHub jobs share its memory (memory.go), and shared is what WatchMemory
	// reads of it: it never waits on a division, which asks Docker.
	divisionMu sync.Mutex
	division   memoryDivision
	shared     atomic.Pointer[sandbox.WorkMemory]
	// stopped are the runs this agent stopped, guarded by startingMu: their runner is read at once, whatever the
	// start's grace.
	stopped map[string]bool
	// setups are the setup steps of the runs whose start began on this agent (setupsteps.go),
	// guarded by startingMu.
	setups map[string]*runSetup

	// limits are the host's, as Symphony last sent them (SetLimits); nil until it does.
	limits atomic.Pointer[capacity.Limits]

	// updating: an agent.update holds the host (HoldForUpdate); a run.start waits for the new build.
	updating bool
}

// PullCredentialSource is the credential of the pull run runID's image needs, which Symphony
// hands over for that run only (channel.Client.ImagePullCredential).
type PullCredentialSource func(ctx context.Context, runID string) (sandbox.RegistryCredential, error)

// PullRefusedSink tells Symphony the registry refused the pull credential set at setAt, for run
// runID's pull.
type PullRefusedSink func(ctx context.Context, runID, setAt string) error

// startCommand is what run.start carries beside its type: the run spec as Symphony built it, the
// run's token, the runner (its tree, the platform the host reported, and the SHA-256 of that
// platform's tarball) and Claude Code (its version, the platform, and the SHA-256 of that
// platform's binary).
type startCommand struct {
	Spec     json.RawMessage `json:"spec"`
	RunToken string          `json:"run_token"`
	Runner   struct {
		Tree     string `json:"tree"`
		Platform string `json:"platform"`
		SHA256   string `json:"sha256"`
	} `json:"runner"`
	ClaudeCode struct {
		Version  string `json:"version"`
		Platform string `json:"platform"`
		SHA256   string `json:"sha256"`
	} `json:"claude_code"`
	// VMLimits are the host's limits as they are now, which its last report may have come before.
	VMLimits *capacity.Limits `json:"vm_limits"`
}

// answerCommand is what an answer carries. DeliveryID names this answer of the question: an answer
// the Director took back (Undo) and gave again is a new delivery of the same question.
type answerCommand struct {
	QuestionID string          `json:"question_id"`
	DeliveryID string          `json:"delivery_id"`
	Answer     json.RawMessage `json:"answer"`
}

// deliveryKey is what the agent delivers once: the answer's delivery, else its question.
func (fields answerCommand) deliveryKey() string {
	if fields.DeliveryID != "" {
		return fields.DeliveryID
	}
	return fields.QuestionID
}

// questionEndedCommand is what a question.ended carries: the question and why it ended.
type questionEndedCommand struct {
	QuestionID string `json:"question_id"`
	Reason     string `json:"reason"`
}

// steerCommand is what a run.steer carries: the steer's id, the Conductor's text and, when the steer
// answers a failed step, that step's id.
type steerCommand struct {
	SteerID    string `json:"steer_id"`
	Text       string `json:"text"`
	FailedStep string `json:"failed_step"`
}

// Handle carries out command, once the agent's sandboxes are restored; a nil error accepts it. One the agent's own stop
// cut short while it waited is refused, and comes again at its next start.
func (r *Runs) Handle(ctx context.Context, command commands.Command) error {
	if err := r.waitUntilRestored(ctx); err != nil {
		return err
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.Sandboxes == nil {
		return errors.New("this host has no sandbox driver")
	}
	if r.updating && command.Type == commandRunStart {
		// Refused, not declined: tried again, it reaches the new build once this agent exits.
		return errors.New("the agent is updating itself: the run starts on its new build")
	}
	switch command.Type {
	case commandRunStart:
		ctx := sandbox.WithSetupSteps(ctx, runSteps{runs: r, runID: command.RunID})
		err := r.start(ctx, command)
		answer := r.declineFailedStart(ctx, command.RunID, err)
		r.endSetup(command.RunID, err == nil)
		return answer
	case commandRunStop:
		return r.onLatestRun(ctx, command, func(ctx context.Context, box sandbox.Sandbox) error { return r.stop(ctx, box, command.RunID) })
	case commandRunRemove:
		return r.onLatestRun(ctx, command, r.remove)
	case commandAnswer:
		return r.answer(ctx, command)
	case commandRunSteer:
		return r.steer(ctx, command)
	case commandQuestionEnded:
		return r.questionEnded(ctx, command)
	default:
		return fmt.Errorf("unknown command type %q", command.Type)
	}
}

// declineFailedStart declines a run.start the agent could not carry out, saying why (a spec it
// cannot read, a runner it could not fetch or verify, a secret it could not fetch, an image it could
// not pull, another runner still up in
// the ticket's sandbox): Symphony ends the run with the reason rather than wait on it. A start that
// cannot succeed on this host until a person acts (permanentStart) is declined permanently, so
// Symphony sends this host no run until its agent restarts or Symphony runs another build; any
// other decline may succeed when the run is sent again. One the agent's own stop cut short (ctx
// ended) is refused, and comes again at its next start.
func (r *Runs) declineFailedStart(ctx context.Context, runID string, err error) error {
	if err == nil || ctx.Err() != nil {
		return err
	}
	var full *commands.Declined
	if errors.As(err, &full) {
		r.Log.Printf("run.start for run %s declined: %v", runID, err)
		return full
	}
	step := r.failSetup(runID, err)
	var permanent permanentStart
	if errors.As(err, &permanent) {
		r.Log.Printf("run.start for run %s declined permanently: %v", runID, err)
		return &commands.Declined{Reason: err.Error(), Permanent: true, Step: step}
	}
	r.Log.Printf("run.start for run %s declined: %v", runID, err)
	return &commands.Declined{Reason: err.Error(), Step: step}
}

// permanentStart is a start failure of the host itself, which no run sent to it can mend until a
// person acts: a host with no runner cache, or one whose sandboxes run another platform than the
// one it reported, so the runner and Claude Code Symphony sends are for the wrong one (the agent's
// setup, until it restarts with another). A fault in one run's spec is not one (a spec it cannot
// read, an unsafe repository name, a spec that contradicts its run.start): it fails that run only.
// Nor is a pull that failed: an image not yet published may be by the next try, and of one the
// registry refused the credential Symphony was told (PullRefused), and holds the runs that need a
// pull until a person replaces the credential.
type permanentStart struct{ err error }

func (p permanentStart) Error() string { return p.err.Error() }
func (p permanentStart) Unwrap() error { return p.err }

func permanent(err error) error { return permanentStart{err: err} }

func (r *Runs) start(ctx context.Context, command commands.Command) error {
	var fields startCommand
	if err := json.Unmarshal(command.Data, &fields); err != nil {
		return fmt.Errorf("unreadable run.start: %w", err)
	}
	if len(fields.Spec) == 0 || fields.RunToken == "" {
		return errors.New("run.start carries no spec or no run token")
	}
	spec, err := sandbox.ParseSpec(fields.Spec)
	if err != nil {
		return err
	}
	if spec.RunID != command.RunID {
		return fmt.Errorf("run.start for run %s carries the spec of run %s", command.RunID, spec.RunID)
	}
	key := spec.SandboxKey()
	if r.started(spec.RunID) {
		r.Log.Printf("run.start for run %s: started before", spec.RunID)
		return nil
	}
	if fields.VMLimits != nil {
		r.SetLimits(fields.VMLimits)
	}
	if full := r.full(ctx, key); full != nil {
		return full
	}
	r.markStarting(spec.RunID, key)
	defer r.endStarting(spec.RunID)
	if latest := r.latestRun(key); latest != "" {
		if latest != spec.RunID {
			state, err := r.Sandboxes.Health(ctx, sandbox.Sandbox{Key: key})
			if err != nil {
				return err
			}
			// Declined: Symphony ends the run, and the ticket's next run comes once this runner ended.
			if state == sandbox.StateRunning {
				return fmt.Errorf("run %s is still running in sandbox %s", latest, key)
			}
		}
	}
	if fields.Runner.Tree != spec.RunnerTree {
		return fmt.Errorf("run.start for run %s names runner %q, its spec %q", spec.RunID, fields.Runner.Tree, spec.RunnerTree)
	}
	if r.Runners == nil {
		return permanent(errors.New("this host has no runner cache"))
	}
	platform, err := HostPlatform(ctx, r.Sandboxes)
	if err != nil {
		return err
	}
	if fields.Runner.Platform != platform {
		return permanent(fmt.Errorf("run.start for run %s carries the runner for %q, this host runs %s", spec.RunID, fields.Runner.Platform, platform))
	}
	if err := r.fetchRunner(ctx, spec, platform, fields.Runner.SHA256); err != nil {
		return err
	}
	if err := r.fetchClaudeCode(ctx, spec, fields, platform); err != nil {
		return err
	}
	if err := r.pullImage(ctx, spec); err != nil {
		return err
	}
	r.fetchBrowserAdapter(ctx, spec)
	env := map[string]string{runTokenVariable: fields.RunToken}
	for _, name := range spec.SecretNames() {
		value, err := r.Secret(ctx, spec.RunID, name)
		if err != nil {
			return fmt.Errorf("secret %s: %w", name, err)
		}
		env[name] = value
	}
	// The other runs and the GitHub jobs share the host's memory with one more, and this sandbox is made with its limits.
	r.divideMemory(ctx, &spec)
	endCreate := sandbox.BeginStep(ctx, sandbox.StepCreateSandbox)
	box, err := r.Sandboxes.Create(ctx, spec)
	endCreate(err)
	var runtimeErr *sandbox.RuntimeError
	if errors.As(err, &runtimeErr) {
		return runtimeErr
	}
	if err != nil {
		return fmt.Errorf("sandbox %s: %w", spec.SandboxKey(), err)
	}
	if err := r.record(spec.RunID, box.Key, fields.Spec); err != nil {
		return err
	}
	// The sandbox's run before this one was seen not running above: it is going no more.
	r.markNotGoing(box.Key)
	// The step ends when Symphony hears the runner: the agent reports it begun, and Symphony ends it.
	_ = sandbox.BeginStep(ctx, sandbox.StepStartRunner)
	if err := r.Sandboxes.StartRunner(ctx, box, sandbox.RunStart{Spec: fields.Spec, Env: env, RunnerTree: spec.RunnerTree, ClaudeCodeVersion: spec.ClaudeCodeVersion, Ended: r.Changed}); err != nil {
		return fmt.Errorf("runner of %s: %w", spec.RunID, err)
	}
	if err := r.markStarted(spec.RunID); err != nil {
		return err
	}
	r.markGoing(box.Key, spec.RunID)
	r.Log.Printf("run %s started in sandbox %s", spec.RunID, box.Key)
	r.prune(ctx)
	return nil
}

// fetchClaudeCode fetches into the cache the Claude Code version the spec names, for the host's
// platform: the keeper (ClaudeCodeKeeper) fetched the pinned one ahead, and Symphony sends a run
// only once the host reports it ready, so this is a check of what the cache holds.
func (r *Runs) fetchClaudeCode(ctx context.Context, spec sandbox.Spec, fields startCommand, platform string) error {
	claudeCode := fields.ClaudeCode
	if claudeCode.Version != spec.ClaudeCodeVersion {
		return fmt.Errorf("run.start for run %s names Claude Code %q, its spec %q", spec.RunID, claudeCode.Version, spec.ClaudeCodeVersion)
	}
	if claudeCode.Platform != platform {
		return permanent(fmt.Errorf("run.start for run %s carries Claude Code for %q, this host runs %s", spec.RunID, claudeCode.Platform, platform))
	}
	return fetchStep(ctx, sandbox.StepGetClaudeCode, r.DownloadClaudeCode, func(download runnerrelease.Download) error {
		_, err := r.Runners.FetchClaudeCode(ctx, claudeCode.Version, platform, claudeCode.SHA256, download)
		return err
	})
}

// fetchRunner fetches into the cache the runner tree the spec names, for the host's platform.
func (r *Runs) fetchRunner(ctx context.Context, spec sandbox.Spec, platform, digest string) error {
	return fetchStep(ctx, sandbox.StepDownloadRunner, r.DownloadRunner, func(download runnerrelease.Download) error {
		_, err := r.Runners.Fetch(ctx, spec.RunnerTree, platform, digest, download)
		return err
	})
}

// fetchStep runs fetch, a fetch into the runner cache with download, as setup step step: the step
// begins when the cache downloads and ends with the fetch; a fetch the cache answered without
// downloading is the step cached, or failed when it failed.
func fetchStep(ctx context.Context, step string, download runnerrelease.Download, fetch func(runnerrelease.Download) error) error {
	var end func(error)
	err := fetch(func(downloadCtx context.Context, key, platform string, out io.Writer) error {
		if end == nil {
			end = sandbox.BeginStep(ctx, step)
		}
		return download(downloadCtx, key, platform, out)
	})
	switch {
	case end != nil:
		end(err)
	case err == nil:
		sandbox.CachedStep(ctx, step)
	default:
		sandbox.BeginStep(ctx, step)(err)
	}
	return err
}

// HostPlatform is the platform of the host's sandboxes, as Symphony names a runner tarball: the
// driver's own (sandbox.PlatformReporter), else the agent binary's.
func HostPlatform(ctx context.Context, driver sandbox.Driver) (string, error) {
	if reporter, ok := driver.(sandbox.PlatformReporter); ok {
		return reporter.Platform(ctx)
	}
	return runnerrelease.Platform(), nil
}

// pullImage pulls the run's image when the host's driver pulls images and the host does not hold
// it, with the credential Symphony hands over for this run; an image held needs none.
func (r *Runs) pullImage(ctx context.Context, spec sandbox.Spec) error {
	puller, ok := r.Sandboxes.(sandbox.ImagePuller)
	if !ok {
		return nil
	}
	held, err := puller.HasImage(ctx, spec.Image)
	if err != nil {
		return err
	}
	if held {
		sandbox.CachedStep(ctx, sandbox.StepPullImage)
		return nil
	}
	endCredential := sandbox.BeginStep(ctx, sandbox.StepPullCredential)
	if r.PullCredential == nil {
		err := errors.New("no way to fetch the image pull credential")
		endCredential(err)
		return err
	}
	credential, err := r.PullCredential(ctx, spec.RunID)
	if err != nil {
		err = fmt.Errorf("the image pull credential: %w", err)
		endCredential(err)
		return err
	}
	endCredential(nil)
	endPull := sandbox.BeginStep(ctx, sandbox.StepPullImage)
	err = puller.PullImage(ctx, spec.Image, credential)
	endPull(err)
	if errors.Is(err, sandbox.ErrPullRefused) && r.PullRefused != nil {
		if told := r.PullRefused(ctx, spec.RunID, credential.SetAt); told != nil {
			r.Log.Printf("telling Symphony the image pull credential was refused: %v", told)
		}
	}
	return err
}

// adapterFetchBound is how long the fetch of a run's browser adapter may take, well inside the time
// Symphony waits for the runner to start.
const adapterFetchBound = 5 * time.Minute

// fetchBrowserAdapter fetches into the host's adapter cache the UI adapter whose browser the run's
// commands use (sandbox.Spec.BrowserAdapter), when the driver fetches adapters
// (sandbox.AdapterFetcher), within AdapterFetchBound (adapterFetchBound when unset). It never fails
// the run's start: a fetch that fails or runs out of time ends its step failed and is logged, and the
// runner, which finds no browser, tells the agent its Playwright tests are left to CI.
func (r *Runs) fetchBrowserAdapter(ctx context.Context, spec sandbox.Spec) {
	adapter := spec.BrowserAdapter
	fetcher, ok := r.Sandboxes.(sandbox.AdapterFetcher)
	if adapter == nil || !ok {
		return
	}
	if fetcher.HasAdapter(adapter.Name, adapter.Tree) {
		sandbox.CachedStep(ctx, sandbox.StepGetUIAdapter)
		return
	}
	bound := r.AdapterFetchBound
	if bound <= 0 {
		bound = adapterFetchBound
	}
	end := sandbox.BeginStep(ctx, sandbox.StepGetUIAdapter)
	fetchCtx, cancel := context.WithTimeout(ctx, bound)
	defer cancel()
	err := fetcher.FetchAdapter(fetchCtx, adapter.Name, adapter.Tree, adapter.Artifact)
	if err != nil && fetchCtx.Err() == context.DeadlineExceeded {
		err = fmt.Errorf("the UI adapter %s was not fetched within %s: %w", adapter.Name, bound, err)
	} else if err != nil {
		err = fmt.Errorf("the UI adapter %s: %w", adapter.Name, err)
	}
	end(err)
	if err != nil {
		r.Log.Printf("run %s goes on without its browser: %v", spec.RunID, err)
	}
}

// prune drops the runner trees, the Claude Code versions and the run images no sandbox's latest run
// names, keeping the pinned Claude Code too: the one just started is the latest of its sandbox, so it stays. What it could not remove
// is logged and tried again at the next start.
func (r *Runs) prune(ctx context.Context) {
	var trees, images []string
	keys, _ := os.ReadDir(filepath.Join(r.Dir, "tickets"))
	for _, key := range keys {
		data, err := os.ReadFile(filepath.Join(r.Dir, "specs", key.Name()))
		if err != nil {
			continue
		}
		spec, err := sandbox.ParseSpec(data)
		if err != nil {
			continue
		}
		trees = append(trees, spec.RunnerTree, runnerrelease.ClaudeCodeFolder(spec.ClaudeCodeVersion))
		if spec.Image != "" {
			images = append(images, spec.Image)
		}
	}
	keep := func() []string {
		if r.PinnedClaudeCode == nil {
			return trees
		}
		return append(trees, r.PinnedClaudeCode())
	}
	if err := r.Runners.Prune(keep); err != nil {
		r.Log.Printf("pruning the runner cache: %v", err)
	}
	if pruner, ok := r.Sandboxes.(sandbox.ImagePruner); ok {
		if err := pruner.PruneImages(ctx, images); err != nil {
			r.Log.Printf("pruning the run images: %v", err)
		}
	}
}

// onLatestRun does action on the sandbox of command's run when it is its sandbox's latest run. A run
// the agent does not know has no sandbox to act on; one its sandbox moved on from (a command sent
// again late) must not touch the run after it: both are done, and a remove forgets the old run.
func (r *Runs) onLatestRun(ctx context.Context, command commands.Command, action func(context.Context, sandbox.Sandbox) error) error {
	key, ok := r.sandboxOf(command.RunID)
	if !ok {
		r.Log.Printf("%s for run %s: no sandbox on this host", command.Type, command.RunID)
		return nil
	}
	if latest := r.latestRun(key); latest != command.RunID {
		r.Log.Printf("%s for run %s: the sandbox's run is now %s", command.Type, command.RunID, latest)
		if command.Type == commandRunRemove {
			return r.forgetRun(command.RunID)
		}
		return nil
	}
	if err := action(ctx, sandbox.Sandbox{Key: key}); err != nil {
		return fmt.Errorf("%s of sandbox %s: %w", command.Type, key, err)
	}
	r.Log.Printf("%s for run %s done in sandbox %s", command.Type, command.RunID, key)
	return nil
}

// stop stops the runner of run runID in box and keeps the sandbox: the run is going no more, so its place is free at
// once, and the host reports it.
func (r *Runs) stop(ctx context.Context, box sandbox.Sandbox, runID string) error {
	if err := r.Sandboxes.Stop(ctx, box); err != nil {
		return err
	}
	r.startingMu.Lock()
	if r.stopped == nil {
		r.stopped = map[string]bool{}
	}
	r.stopped[runID] = true
	r.startingMu.Unlock()
	r.markNotGoing(box.Key)
	r.tellChanged()
	return nil
}

// remove deletes box, whether a run is going in it or not, and whatever places the host has left: the host reports at
// once that it is gone.
func (r *Runs) remove(ctx context.Context, box sandbox.Sandbox) error {
	if err := r.Sandboxes.Remove(ctx, box); err != nil {
		return err
	}
	r.markNotGoing(box.Key)
	err := r.forget(box.Key)
	r.tellChanged()
	return err
}

func (r *Runs) tellChanged() {
	if r.Changed != nil {
		r.Changed()
	}
}

// answer delivers an answer to its run's runner once. An answer no runner will ever take (a run the
// agent does not know, one its ticket moved on from, a sandbox that is gone) is dropped and
// accepted, so Symphony does not send it again. One whose sandbox is there but whose runner does not
// listen yet (stopped, or started with no runner on its socket) is refused, so Symphony keeps it and
// sends it again.
func (r *Runs) answer(ctx context.Context, command commands.Command) error {
	var fields answerCommand
	if err := json.Unmarshal(command.Data, &fields); err != nil || fields.QuestionID == "" {
		return errors.New("an answer without a question_id")
	}
	delivery := fields.deliveryKey()
	if r.answered[delivery] {
		return nil
	}
	// Each answer retries on its own, so one the person changed since can come after its
	// replacement: the runner keeps the newest.
	if r.newerAnswered(fields.QuestionID, delivery) {
		return r.drop(delivery, command.RunID, "a newer answer to its question reached the runner")
	}
	key, ok := r.sandboxOf(command.RunID)
	if !ok || r.latestRun(key) != command.RunID {
		return r.drop(delivery, command.RunID, "no runner of the run on this host")
	}
	box := sandbox.Sandbox{Key: key}
	state, err := r.Sandboxes.Health(ctx, box)
	if err != nil {
		return err
	}
	switch state {
	case sandbox.StateRunning:
	case sandbox.StateMissing:
		return r.drop(delivery, command.RunID, "the sandbox is "+string(state))
	default:
		return fmt.Errorf("answer %s: the sandbox is %s, its runner does not listen yet", fields.QuestionID, state)
	}
	message := sandbox.ControlMessage{Type: sandbox.ControlAnswer, QuestionID: fields.QuestionID, Answer: fields.Answer}
	if err := r.Sandboxes.Deliver(ctx, box, message); err != nil {
		return fmt.Errorf("answer %s: %w", fields.QuestionID, err)
	}
	r.markAnswered(delivery)
	r.Log.Printf("answer %s delivered to run %s", delivery, command.RunID)
	return nil
}

// questionEnded tells its run's runner that a question it waits on was withdrawn, so it stops
// waiting. One no runner will ever take (a run the agent does not know, one its ticket moved on
// from, a sandbox that is gone) is accepted with nothing to do; one whose runner does not listen yet
// is refused, and Symphony sends it again.
func (r *Runs) questionEnded(ctx context.Context, command commands.Command) error {
	var fields questionEndedCommand
	if err := json.Unmarshal(command.Data, &fields); err != nil || fields.QuestionID == "" {
		return errors.New("a question.ended without a question_id")
	}
	key, ok := r.sandboxOf(command.RunID)
	if !ok || r.latestRun(key) != command.RunID {
		r.Log.Printf("question %s ended for run %s: no runner of the run on this host", fields.QuestionID, command.RunID)
		return nil
	}
	box := sandbox.Sandbox{Key: key}
	state, err := r.Sandboxes.Health(ctx, box)
	if err != nil {
		return err
	}
	switch state {
	case sandbox.StateRunning:
	case sandbox.StateMissing:
		return nil
	default:
		return fmt.Errorf("question %s ended: the sandbox is %s, its runner does not listen yet", fields.QuestionID, state)
	}
	message := sandbox.ControlMessage{Type: sandbox.ControlQuestionEnded, QuestionID: fields.QuestionID, Text: fields.Reason}
	if err := r.Sandboxes.Deliver(ctx, box, message); err != nil {
		return fmt.Errorf("question %s ended: %w", fields.QuestionID, err)
	}
	r.Log.Printf("question %s ended for run %s", fields.QuestionID, command.RunID)
	return nil
}

// steer delivers the Conductor's guidance to its run's runner once, which gives it to the agent at
// its next turn. A steer no runner will take (a run the agent does not know, one its ticket moved on
// from, a sandbox with no runner) is declined, saying why: Symphony records it as undelivered and
// does not send it again. One that failed to reach a running runner is refused, and tried again.
func (r *Runs) steer(ctx context.Context, command commands.Command) error {
	var fields steerCommand
	if err := json.Unmarshal(command.Data, &fields); err != nil || fields.SteerID == "" || fields.Text == "" {
		return errors.New("a run.steer without a steer_id or a text")
	}
	if r.steered[fields.SteerID] {
		return nil
	}
	key, ok := r.sandboxOf(command.RunID)
	if !ok || r.latestRun(key) != command.RunID {
		return r.declineSteer(fields.SteerID, command.RunID, "no runner of the run on this host")
	}
	box := sandbox.Sandbox{Key: key}
	state, err := r.Sandboxes.Health(ctx, box)
	if err != nil {
		return err
	}
	if state != sandbox.StateRunning {
		return r.declineSteer(fields.SteerID, command.RunID, "the run's sandbox is "+string(state))
	}
	message := sandbox.ControlMessage{Type: sandbox.ControlSteer, Text: fields.Text, FailedStep: fields.FailedStep}
	if err := r.Sandboxes.Deliver(ctx, box, message); err != nil {
		return fmt.Errorf("steer %s: %w", fields.SteerID, err)
	}
	r.markSteered(fields.SteerID)
	r.Log.Printf("steer %s delivered to run %s", fields.SteerID, command.RunID)
	return nil
}

func (r *Runs) declineSteer(steerID, runID, why string) error {
	r.Log.Printf("steer %s for run %s declined: %s", steerID, runID, why)
	return commands.Decline(why)
}

func (r *Runs) markSteered(steerID string) {
	if r.steered == nil {
		r.steered = map[string]bool{}
	}
	r.steered[steerID] = true
}

func (r *Runs) drop(delivery, runID, why string) error {
	r.Log.Printf("answer %s for run %s dropped: %s", delivery, runID, why)
	r.markAnswered(delivery)
	return nil
}

// deliverySeq is the order of a delivery of question's answer: 0 for the first ("<question>"),
// 2N-1 for the notice that the Nth answer was taken back ("<question>:N:back"), 2N for the answer
// given after N were taken back ("<question>:N"); -1 for another question's, or one it cannot read.
func deliverySeq(question, delivery string) int {
	if delivery == question {
		return 0
	}
	rest, ok := strings.CutPrefix(delivery, question+":")
	if !ok {
		return -1
	}
	rest, back := strings.CutSuffix(rest, ":back")
	n, err := strconv.Atoi(rest)
	if err != nil {
		return -1
	}
	if back {
		return 2*n - 1
	}
	return 2 * n
}

// newerAnswered reports whether an answer to question given after delivery reached its runner.
func (r *Runs) newerAnswered(question, delivery string) bool {
	seq := deliverySeq(question, delivery)
	for answered := range r.answered {
		if deliverySeq(question, answered) > seq {
			return true
		}
	}
	return false
}

func (r *Runs) markAnswered(questionID string) {
	if r.answered == nil {
		r.answered = map[string]bool{}
	}
	r.answered[questionID] = true
}

// HoldForUpdate holds the host for an agent.update: declined until Restore is over, while a run is starting or a
// sandbox's runner is running (or its state cannot be read); held, every run.start is refused until
// ReleaseUpdateHold, and comes again to the new build. A sandbox kept without a runner does not
// hold the update, nor one whose run is in waiting (its runner waits on a person's answer, which
// Symphony delivers again): the new agent sets it up again (Restore).
func (r *Runs) HoldForUpdate(ctx context.Context, waiting []string) error {
	if starting := r.startingRuns(); len(starting) > 0 {
		return commands.Decline("run " + starting[0] + " is starting")
	}
	if !r.isRestored() {
		return commands.Decline("the host is setting up its sandboxes again")
	}
	// A run's command being carried out (a start pulling its image) holds mu: declined, not waited.
	if !r.mu.TryLock() {
		return commands.Decline("the host is carrying out a run's command")
	}
	defer r.mu.Unlock()
	if r.Sandboxes != nil {
		keys, _ := os.ReadDir(filepath.Join(r.Dir, "tickets"))
		for _, key := range keys {
			if r.waitsOnAnswer(key.Name(), waiting) {
				continue
			}
			state, err := r.Sandboxes.Health(ctx, sandbox.Sandbox{Key: key.Name()})
			if err != nil {
				return commands.Decline(fmt.Sprintf("sandbox %s: its runner's state is unknown: %v", key.Name(), err))
			}
			if state == sandbox.StateRunning {
				return commands.Decline("a runner is running in sandbox " + key.Name())
			}
		}
	}
	r.updating = true
	return nil
}

// waitsOnAnswer is whether the run sandbox key holds is one of waiting.
func (r *Runs) waitsOnAnswer(key string, waiting []string) bool {
	runID, err := os.ReadFile(filepath.Join(r.Dir, "tickets", key))
	return err == nil && slices.Contains(waiting, string(runID))
}

// ReleaseUpdateHold ends the hold of an agent.update that failed: runs start again.
func (r *Runs) ReleaseUpdateHold() {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.updating = false
}

// SetLimits makes limits, which Symphony sent, the host's; nil from a Symphony that sets none.
func (r *Runs) SetLimits(limits *capacity.Limits) {
	r.limits.Store(limits)
	if driver, ok := r.Sandboxes.(sandbox.HeavySteps); ok {
		atOnce := 0
		if limits != nil {
			atOnce = limits.HeavySteps
		}
		driver.HeavySteps().SetLimit(atOnce)
	}
}

// PlaceMaxMB is the most memory a GitHub job may use that does not share the host's with the runs (ShareWithGitHubJob), 0
// while Symphony set no limits.
func (r *Runs) PlaceMaxMB() int {
	if limits := r.limits.Load(); limits != nil {
		return limits.PlaceMaxMB
	}
	return 0
}

// PlaceDiskGB is the most disk a GitHub job may use, its place's share of the host's less what the rest of the host needs;
// that of a host of one place while Symphony set no limits, as a job may start before they came.
func (r *Runs) PlaceDiskGB() int {
	limits := r.limits.Load()
	if limits == nil {
		limits = &capacity.Limits{Places: 1}
	}
	return limits.PlaceDiskGB(machine.DiskGB())
}

// FreeMemoryFloorMB is the memory that stays free on the host, 0 while Symphony set no limits.
func (r *Runs) FreeMemoryFloorMB() int {
	if limits := r.limits.Load(); limits != nil {
		return limits.FreeMemoryFloorMB
	}
	return 0
}

// SandboxKeys are the keys of the sandboxes on this host, with a run going in them or not: what the host's disk holds
// of its tickets. None of them holds a place by being there. It reads Dir without waiting for a command being carried
// out (a sandbox's image may take minutes to pull).
func (r *Runs) SandboxKeys() []string {
	keys := []string{}
	entries, _ := os.ReadDir(filepath.Join(r.Dir, "tickets"))
	for _, entry := range entries {
		keys = append(keys, entry.Name())
	}
	return keys
}

// SandboxesWithGoingRun are the keys of the sandboxes that hold a place, sorted: those whose run.start is being carried
// out, and those whose latest run's runner was started and is not known gone. It is what the last report's reading of
// the runners found (Reported), with the runs started, stopped and removed since: no runner is asked.
func (r *Runs) SandboxesWithGoingRun() []string {
	r.startingMu.Lock()
	defer r.startingMu.Unlock()
	return r.goingKeys()
}

// goingRuns are the runs of SandboxesWithGoingRun, by the key of their sandbox.
func (r *Runs) goingRuns() map[string]string {
	r.startingMu.Lock()
	defer r.startingMu.Unlock()
	runs := maps.Clone(r.going)
	if runs == nil {
		runs = map[string]string{}
	}
	for runID, key := range r.starting {
		runs[key] = runID
	}
	return runs
}

// goingKeys is SandboxesWithGoingRun with startingMu held.
func (r *Runs) goingKeys() []string {
	keys := []string{}
	for key := range r.going {
		keys = append(keys, key)
	}
	for _, key := range r.starting {
		if _, listed := r.going[key]; !listed {
			keys = append(keys, key)
		}
	}
	slices.Sort(keys)
	return slices.Compact(keys)
}

// full declines a start in sandbox key when the other sandboxes with a going run take every place the host's limits
// give tickets: the sandbox being started is never counted against itself, and a sandbox no run is going in counts for
// nothing. Symphony counts the same before it sends a run: this holds where its count was of an older report. An agent
// that has not read its runners since it started reads them here, once.
func (r *Runs) full(ctx context.Context, key string) error {
	limits := r.limits.Load()
	if limits == nil {
		return nil
	}
	r.startingMu.Lock()
	read := r.goingRead
	r.startingMu.Unlock()
	if !read {
		r.Reported(ctx, r.now())
	}
	others := slices.DeleteFunc(r.SandboxesWithGoingRun(), func(going string) bool { return going == key })
	if len(others) < limits.TicketPlaces() {
		return nil
	}
	reason := fmt.Sprintf("the host has no place left: a run is going for %d other tickets, of the %d it takes", len(others), limits.TicketPlaces())
	return &commands.Declined{Code: commands.DeclinedFull, Reason: reason}
}

func (r *Runs) markGoing(key, runID string) {
	r.startingMu.Lock()
	defer r.startingMu.Unlock()
	if r.going == nil {
		r.going = map[string]string{}
	}
	r.going[key] = runID
	r.goingChanges++
}

func (r *Runs) markNotGoing(key string) {
	r.startingMu.Lock()
	defer r.startingMu.Unlock()
	delete(r.going, key)
	r.goingChanges++
}

// Reported is what the host reports of its runs at now: the runs whose run.start is being carried
// out (starting), then each sandbox's latest run that was started, and whether its runner is gone:
// the driver saw it end (sandbox.RunnerEnds: reported at once, with how it ended), or the sandbox's
// health is not running, past the start's grace (RunnerStartGrace) or once this agent stopped the run. A health the
// driver cannot read says nothing: the runner is not gone. A runner started before the host's last restart is gone with
// that boot, at once, and the run says so (HostRestarted). It reads Dir without waiting for a
// command being carried out, as SandboxKeys does.
func (r *Runs) Reported(ctx context.Context, now time.Time) []manifest.Run {
	reported, _, _ := r.ReportedWithPlaces(ctx, now)
	return reported
}

// ReportedWithPlaces is Reported with the number of places those runs hold: the sandboxes with a run that is going,
// one the list says is starting or whose runner is not gone. What it read is what SandboxesWithGoingRun answers until
// the next reading. A run whose runner could not be asked about is reported as going, and the error is why.
func (r *Runs) ReportedWithPlaces(ctx context.Context, now time.Time) ([]manifest.Run, int, error) {
	var unread error
	reported := []manifest.Run{}
	if r.Sandboxes == nil {
		return reported, 0, nil
	}
	r.startingMu.Lock()
	changes := r.goingChanges
	starting := map[string]string{}
	for runID, key := range r.starting {
		starting[runID] = key
	}
	r.startingMu.Unlock()
	// going are the runs this reading found going by their sandbox, gone the ones it found gone.
	going, gone := map[string]string{}, map[string]string{}
	for runID, key := range starting {
		going[key] = runID
		reported = append(reported, manifest.Run{RunID: runID, Starting: true, SetupSteps: r.setupSteps(runID)})
	}
	keys, _ := os.ReadDir(filepath.Join(r.Dir, "tickets"))
	for _, key := range keys {
		runID := r.latestRun(key.Name())
		started, err := os.Stat(filepath.Join(r.Dir, "started", runID))
		if _, listed := starting[runID]; listed {
			continue
		}
		if runID == "" || err != nil {
			continue
		}
		box := sandbox.Sandbox{Key: key.Name()}
		run := manifest.Run{RunID: runID, SetupSteps: r.setupSteps(runID)}
		if r.hostRestartedSince(runID) {
			run.RunnerGone, run.HostRestarted = true, true
			gone[box.Key] = runID
			reported = append(reported, run)
			continue
		}
		// A runner the agent saw end is gone now, whatever the grace, and says how it ended.
		if ends, ok := r.Sandboxes.(sandbox.RunnerEnds); ok {
			if end, ended := ends.RunnerEnd(box); ended {
				run.RunnerGone, run.RunnerEnd = true, &manifest.RunnerEnd{Status: end.Status, Output: end.Output}
			}
		}
		if !run.RunnerGone && (now.Sub(started.ModTime()) >= RunnerStartGrace || r.wasStopped(runID)) {
			state, err := r.Sandboxes.Health(ctx, box)
			if err != nil {
				unread = errors.Join(unread, fmt.Errorf("the runner of %s: %w", runID, err))
			}
			run.RunnerGone = err == nil && state != sandbox.StateRunning
			if kills, ok := r.Sandboxes.(sandbox.MemoryKills); ok && run.RunnerGone {
				if stop, stopped := kills.StoppedForMemory(ctx, box); stopped {
					run.OutOfMemoryMB, run.GuaranteedMemoryMB = stop.UsedMB, stop.GuaranteedMB
				}
			}
		}
		if run.RunnerGone {
			gone[box.Key] = runID
		} else {
			going[box.Key] = runID
		}
		reported = append(reported, run)
	}
	r.keepRead(going, gone, starting, changes)
	r.divideMemoryAgain(ctx)
	return reported, len(going), unread
}

// keepRead keeps what a report's reading found as what SandboxesWithGoingRun answers. A run it found gone is going no
// more: a runner never starts twice, so that holds whatever came since. The runs it found going are kept only when no
// command put or took one since the reading began (changes is goingChanges as it began): a reading taken before a
// run.stop must not give the stopped run its place back, and the next reading settles it.
func (r *Runs) keepRead(going, gone, starting map[string]string, changes int) {
	r.startingMu.Lock()
	defer r.startingMu.Unlock()
	for key, runID := range gone {
		if r.going[key] == runID {
			delete(r.going, key)
		}
	}
	if changes != r.goingChanges {
		return
	}
	if r.going == nil {
		r.going = map[string]string{}
	}
	for key, runID := range going {
		if _, starts := starting[runID]; !starts {
			r.going[key] = runID
		}
	}
	r.goingRead = true
}

func (r *Runs) wasStopped(runID string) bool {
	r.startingMu.Lock()
	defer r.startingMu.Unlock()
	return r.stopped[runID]
}

// Restore sets up again the sandboxes the agent holds, from their latest specs, as
// the agent starts: their egress lives in the agent's process, and a host's restart stops them. A driver that takes its
// runners on itself (sandbox.Recovering) does that instead: a sandbox with no run going in it stays off. The commands
// that came meanwhile are carried out once it is over (restored), whatever could not be restored; it runs once.
func (r *Runs) Restore(ctx context.Context) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if !r.isRestored() {
		defer close(r.restored)
	}
	if r.Sandboxes == nil {
		return
	}
	if recovering, ok := r.Sandboxes.(sandbox.Recovering); ok {
		if err := recovering.Recover(ctx, r.tellChanged); err != nil {
			r.Log.Printf("the runs an earlier agent left could not be taken on: %v", err)
		}
		return
	}
	keys, _ := os.ReadDir(filepath.Join(r.Dir, "tickets"))
	for _, key := range keys {
		data, err := os.ReadFile(filepath.Join(r.Dir, "specs", key.Name()))
		if err == nil {
			var spec sandbox.Spec
			if spec, err = sandbox.ParseSpec(data); err == nil {
				r.restoreMemoryRoom(spec)
				_, err = r.Sandboxes.Create(ctx, spec)
			}
		}
		if err != nil {
			r.Log.Printf("sandbox %s not restored: %v", key.Name(), err)
		}
	}
}

// waitUntilRestored waits for the end of Restore; an error when ctx ended first.
func (r *Runs) waitUntilRestored(ctx context.Context) error {
	if r.isRestored() {
		return nil
	}
	select {
	case <-r.restored:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// isRestored is whether no restore is left to wait for.
func (r *Runs) isRestored() bool {
	if r.restored == nil {
		return true
	}
	select {
	case <-r.restored:
		return true
	default:
		return false
	}
}

func (r *Runs) record(runID, key string, spec []byte) error {
	for _, dir := range []string{"runs", "tickets", "specs", "started"} {
		if err := os.MkdirAll(filepath.Join(r.Dir, dir), 0o700); err != nil {
			return err
		}
	}
	if err := os.WriteFile(filepath.Join(r.Dir, "runs", runID), []byte(key), 0o600); err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(r.Dir, "specs", key), spec, 0o600); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(r.Dir, "tickets", key), []byte(runID), 0o600)
}

// forget deletes what the agent knew of the sandbox and its runs.
func (r *Runs) forget(key string) error {
	runs, _ := os.ReadDir(filepath.Join(r.Dir, "runs"))
	for _, run := range runs {
		if known, _ := r.sandboxOf(run.Name()); known == key {
			if err := r.forgetRun(run.Name()); err != nil {
				return err
			}
		}
	}
	for _, dir := range []string{"specs", "tickets"} {
		if err := os.Remove(filepath.Join(r.Dir, dir, key)); err != nil && !os.IsNotExist(err) {
			return err
		}
	}
	return nil
}

// forgetRun deletes what the agent knew of one run.
func (r *Runs) forgetRun(runID string) error {
	r.startingMu.Lock()
	delete(r.stopped, runID)
	r.startingMu.Unlock()
	for _, dir := range []string{"runs", "started"} {
		if err := os.Remove(filepath.Join(r.Dir, dir, runID)); err != nil && !os.IsNotExist(err) {
			return err
		}
	}
	return nil
}

// markStarting says run runID's run.start is being carried out, in sandbox key; endStarting that it ended.
func (r *Runs) markStarting(runID, key string) {
	r.startingMu.Lock()
	defer r.startingMu.Unlock()
	if r.starting == nil {
		r.starting = map[string]string{}
	}
	r.starting[runID] = key
}

func (r *Runs) endStarting(runID string) {
	r.startingMu.Lock()
	defer r.startingMu.Unlock()
	delete(r.starting, runID)
}

func (r *Runs) startingRuns() []string {
	r.startingMu.Lock()
	defer r.startingMu.Unlock()
	runIDs := make([]string, 0, len(r.starting))
	for runID := range r.starting {
		runIDs = append(runIDs, runID)
	}
	return runIDs
}

// markStarted records that the run's runner was started, and in which boot of the host: the run is never started twice.
func (r *Runs) markStarted(runID string) error {
	return os.WriteFile(filepath.Join(r.Dir, "started", runID), []byte(r.bootID()), 0o600)
}

// hostRestartedSince says the host restarted since the run's runner was started. A mark without its boot (an agent from
// before it was kept, a system that does not name one) says nothing.
func (r *Runs) hostRestartedSince(runID string) bool {
	startedIn, err := os.ReadFile(filepath.Join(r.Dir, "started", runID))
	now := r.bootID()
	return err == nil && len(startedIn) > 0 && now != "" && string(startedIn) != now
}

func (r *Runs) bootID() string {
	if r.BootID != nil {
		return r.BootID()
	}
	return machine.BootID()
}

func (r *Runs) started(runID string) bool {
	_, err := os.Stat(filepath.Join(r.Dir, "started", runID))
	return err == nil
}

func (r *Runs) sandboxOf(runID string) (string, bool) {
	if sandbox.CheckName(runID) != nil {
		return "", false
	}
	return readName(filepath.Join(r.Dir, "runs", runID))
}

func (r *Runs) latestRun(key string) string {
	runID, _ := readName(filepath.Join(r.Dir, "tickets", key))
	return runID
}

func readName(path string) (string, bool) {
	data, err := os.ReadFile(path)
	if err != nil {
		return "", false
	}
	name := strings.TrimSpace(string(data))
	return name, sandbox.CheckName(name) == nil
}
