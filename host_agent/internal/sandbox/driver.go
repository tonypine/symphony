// Package sandbox is what a host's runs run in: one sandbox per ticket, which lives across the
// ticket's runs (the ticket's workspace), one per pull request's run, which is that run's alone,
// and one runner per run inside it. A driver makes and
// drives the sandboxes of one host kind: Docker containers on Linux (sandbox/docker), a user
// account and Seatbelt on macOS.
package sandbox

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"sort"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/egress"
	"github.com/tonypine/symphony/host_agent/internal/heavy"
)

// Driver makes and drives the sandboxes of one host kind.
type Driver interface {
	// Create makes the ticket's sandbox from spec, or finds it: a sandbox that exists is kept,
	// started again when it was stopped, and its egress set to spec's allowlist.
	Create(ctx context.Context, spec Spec) (Sandbox, error)
	// StartRunner writes the run's spec into the sandbox and starts the runner on it, with
	// start.Env as the only variables the runner gets from the host.
	StartRunner(ctx context.Context, sandbox Sandbox, start RunStart) error
	// Deliver writes message to the runner's control socket.
	Deliver(ctx context.Context, sandbox Sandbox, message ControlMessage) error
	// Stop stops the runner's run and keeps the sandbox; one with no runner is stopped already.
	Stop(ctx context.Context, sandbox Sandbox) error
	// Remove cancels the runner and deletes the sandbox and its workspace; one that is gone is removed.
	Remove(ctx context.Context, sandbox Sandbox) error
	// Health is the state of the sandbox and its runner.
	Health(ctx context.Context, sandbox Sandbox) (State, error)
}

// RunnerEnds is a driver that knows how the runner it started last in a sandbox ended: a host
// reports it with the run, so a runner that ended without reporting its run's end says why.
type RunnerEnds interface {
	// RunnerEnd is how the sandbox's last runner ended, false while it runs, before any was
	// started, and after an agent's restart (the agent that started it saw it end).
	RunnerEnd(sandbox Sandbox) (RunnerEnd, bool)
}

// Recovering is a driver whose sandboxes' runners go on without the agent that started them, and are taken on again: an
// agent that starts has it do so in place of making each sandbox again.
type Recovering interface {
	// Recover takes on the runners that still run; ended is told of each one's end.
	Recover(ctx context.Context, ended func()) error
}

// HeavySteps is a driver whose sandboxes' runners ask for their heavy steps' turns on their agent socket (heavy.Handler).
type HeavySteps interface {
	// HeavySteps is the queue they wait in.
	HeavySteps() *heavy.Queue
}

// MemoryKills is a driver whose sandboxes are each held to their memory, and who knows when the system killed a process
// of one for using all of it.
type MemoryKills interface {
	// MemoryKilledAt is the memory the sandbox is held to, in MB, when the system killed a process of it for using all
	// of that since its last runner was started; zero when it did not, or it can't be known.
	MemoryKilledAt(ctx context.Context, sandbox Sandbox) int
}

// MemoryShares is a driver whose sandboxes share the host's memory: one alone may use all the host has for sandboxes
// (Limits.MemoryMB of a spec that reserves), and while several run each is held to its part of it.
type MemoryShares interface {
	// MemoryNeededMB is the least the sandbox can be held to now, in MB: what it uses and a margin to grow in, the same
	// of its app services, never less than its reserve. False for a sandbox it can't be read of: one not made yet, or stopped.
	MemoryNeededMB(ctx context.Context, sandbox Sandbox) (int, bool)
	// HoldMemory holds the sandbox, its app services included, to memoryMB from now on, while goingRuns runs, its own
	// included, share the host's memory.
	HoldMemory(ctx context.Context, sandbox Sandbox, memoryMB, goingRuns int) error
}

// RunnerEnd is how a runner's process ended: its exit status as the system says it ("exit status
// 1", "signal: killed") and the end of what it printed, standard output and error (OutputTail).
type RunnerEnd struct {
	Status string
	Output string
}

// The most of a runner's output its end keeps: its last lines, and bytes.
const (
	RunnerEndLines = 40
	RunnerEndBytes = 4000
)

// shortestSecret is the least a value is looked for by: a shorter word is in any text (the runner's
// SymphonyElixir.Runner.SecretRedaction looks for the same).
const shortestSecret = 6

// OutputTail is the end of output, a runner's: its last RunnerEndLines lines, RunnerEndBytes at
// most (whole lines when they fit), with each value of secrets (the variables the runner got)
// replaced by its name, so no token leaves the host with it: as it is, without the blanks around it, and line
// by line when it has several.
func OutputTail(output string, secrets map[string]string) string {
	names := make([]string, 0, len(secrets))
	for name := range secrets {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		value := strings.TrimSpace(secrets[name])
		for _, part := range append([]string{value}, strings.Split(value, "\n")...) {
			if part = strings.TrimSpace(part); len(part) >= shortestSecret {
				output = strings.ReplaceAll(output, part, "["+name+"]")
			}
		}
	}
	lines := strings.Split(strings.TrimRight(output, "\n"), "\n")
	if len(lines) > RunnerEndLines {
		lines = lines[len(lines)-RunnerEndLines:]
	}
	tail := strings.Join(lines, "\n")
	for len(tail) > RunnerEndBytes {
		cut := strings.IndexByte(tail, '\n')
		if cut < 0 || len(lines) == 1 {
			return strings.ToValidUTF8(tail[len(tail)-RunnerEndBytes:], "")
		}
		lines = lines[1:]
		tail = tail[cut+1:]
	}
	return tail
}

// Sandbox is one sandbox, named by its key (Spec.SandboxKey): a ticket's is keyed by the ticket
// ("<repo_key>-<issue_id>") and lives across its runs, a pull request's run's by the run
// ("run-<run_id>").
type Sandbox struct {
	Key string
}

// RunStart is what a run's runner starts with: the run spec as Symphony sent it, its environment
// (the run token and the credentials the spec names), the runner tree whose release the host
// fetched into its runner cache (runnerrelease), which the driver starts, and the Claude Code
// version the host fetched into the same cache, which the driver puts on the runner's PATH.
type RunStart struct {
	Spec              []byte
	Env               map[string]string
	RunnerTree        string
	ClaudeCodeVersion string
	// Ended, when set, is told the runner ended, by a driver that sees it end (RunnerEnds), so the
	// host reports the end at once rather than at its next heartbeat.
	Ended func()
}

// ImagePruner is a driver whose sandboxes run from images it pulls (Docker): PruneImages removes
// the run images no sandbox uses, keeping keep, the images of the sandboxes' latest runs.
type ImagePruner interface {
	PruneImages(ctx context.Context, keep []string) error
}

// PlatformReporter is a driver that knows the platform its sandboxes run, as Symphony names a
// runner tarball (linux-amd64, linux-arm64, darwin-arm64): a Docker host's is its daemon's
// architecture, not the agent binary's. The host reports it, and Symphony sends that platform's
// runner.
type PlatformReporter interface {
	Platform(ctx context.Context) (string, error)
}

// ImagePuller is a driver whose sandboxes run from images it pulls itself (Docker) from a private
// registry: RunImages are the run images the host holds, which it reports, so Symphony knows which
// runs need no pull; PullImage pulls image with credential, which Symphony hands over for that
// pull only and the driver never keeps. A driver never pulls an image on its own when it makes a
// sandbox.
type ImagePuller interface {
	RunImages(ctx context.Context) ([]string, error)
	HasImage(ctx context.Context, image string) (bool, error)
	PullImage(ctx context.Context, image string, credential RegistryCredential) error
}

// AdapterFetcher is a driver that copies a UI adapter's folder out of its artifact into the host's
// adapter cache, which its sandboxes read at /opt/symphony/adapters: HasAdapter says the folder of
// adapter at tree is there already, and FetchAdapter puts it there (artifact names the image
// Symphony built it as). A fetch cut short leaves only its .partial folder, which the next fetch
// removes, so no sandbox sees a half-copied adapter.
type AdapterFetcher interface {
	HasAdapter(adapter, tree string) bool
	FetchAdapter(ctx context.Context, adapter, tree, artifact string) error
}

// RegistryCredential is a registry login: a user and a token that reads its packages, and when
// it was set (SetAt, as Symphony gives it), which names this credential when the registry refuses it.
type RegistryCredential struct {
	Username string `json:"username"`
	Token    string `json:"token"`
	SetAt    string `json:"set_at"`
}

// ErrPullRefused is a pull the registry refused the credential of (unauthorized, denied): a
// person must replace it, so trying again with it cannot work.
var ErrPullRefused = errors.New("the registry refused the image pull credential")

// RuntimeError is a runtime of the run's manifest the host cannot give its sandbox (one it may not
// install, or whose install failed): Reason is the run's reason as it stands, which the agent
// declines the start with unwrapped.
type RuntimeError struct {
	Reason string
}

func (e *RuntimeError) Error() string { return e.Reason }

// The control messages of the runner's control socket (SymphonyElixir.Runner.ControlSocket).
const (
	ControlAnswer = "answer"
	ControlSteer  = "steer"
	ControlStop   = "stop"
	ControlCancel = "cancel"
	// ControlQuestionEnded: a question the run waits on was withdrawn; Text says why.
	ControlQuestionEnded = "question_ended"
)

// ControlMessage is one line of the runner's control socket.
type ControlMessage struct {
	Type       string          `json:"type"`
	QuestionID string          `json:"question_id,omitempty"`
	Answer     json.RawMessage `json:"answer,omitempty"`
	// Text is a steer's guidance, which the runner gives its agent at the next turn, or why a
	// question ended.
	Text string `json:"text,omitempty"`
	// FailedStep is the failed step a steer answers; the runner lets a step that passed since be.
	FailedStep string `json:"failed_step,omitempty"`
}

// State is how a sandbox is.
type State string

// The states of a sandbox.
const (
	// StateMissing: there is no sandbox.
	StateMissing State = "missing"
	// StateStopped: the sandbox exists and is not running.
	StateStopped State = "stopped"
	// StateIdle: the sandbox runs, no runner listens in it.
	StateIdle State = "idle"
	// StateRunning: a runner listens on the sandbox's control socket.
	StateRunning State = "running"
)

// Spec is what a driver reads of a run spec (SymphonyElixir.RemoteRuns.RunSpec).
type Spec struct {
	RunID   string  `json:"run_id"`
	Subject Subject `json:"subject"`
	Ticket  Ticket  `json:"ticket"`
	Image   string  `json:"image"`
	// RunnerTree names the runner release the run's runner is (runnerrelease).
	RunnerTree string `json:"runner_tree"`
	// ClaudeCodeVersion names the Claude Code the run uses (runnerrelease.FetchClaudeCode).
	ClaudeCodeVersion string   `json:"claude_code_version"`
	Limits            Limits   `json:"limits"`
	Egress            []string `json:"egress"`
	// InternetAccess is the repository's internet access for its runs: "strict" (the allowlist) or
	// InternetAccessOpen (any host). A spec without one is strict.
	InternetAccess string   `json:"internet_access"`
	Credentials    []string `json:"credentials"`
	APIURL         string   `json:"api_url"`
	// AppServiceImages are the images of the app services the run may start (its manifest's
	// products' app.services, as Symphony names them): the agent pulls and runs no other, whatever
	// the sandbox asks for. A spec without them starts none.
	AppServiceImages []string `json:"app_service_images"`
	// BrowserAdapter, when set, is the UI adapter whose headless browser the run's commands use (a
	// coding run on a web product): the host fetches it into its adapter cache before it makes the
	// sandbox (AdapterFetcher). It opens no tool.
	BrowserAdapter *Adapter `json:"browser_adapter"`
	Manifest       struct {
		Toolchain Toolchain `json:"toolchain"`
	} `json:"manifest"`
}

// Adapter is a UI adapter of a run spec: its name, the tree of its folder in Symphony's build, and the
// artifact it is published as.
type Adapter struct {
	Name     string `json:"name"`
	Tree     string `json:"tree"`
	Artifact string `json:"artifact"`
}

// Subject is what a run works for: a ticket ("ticket") or a pull request with no ticket
// ("pull_request"). A spec without one is a ticket's.
type Subject struct {
	Type string `json:"type"`
}

// subjectPullRequest is the subject type of a pull request's run.
const subjectPullRequest = "pull_request"

// Ticket is the ticket a run works on; a pull request's run names its own ledger identity here.
type Ticket struct {
	RepoKey string `json:"repo_key"`
	IssueID string `json:"issue_id"`
}

// Limits are a sandbox's share of the host: the most it may use, and MemoryReservationMB, the memory it keeps when the
// host runs short; zero from a Symphony that reserves none. From one that reserves, MemoryMB is what the host has for
// its sandboxes together and CPUs every core of it: a sandbox alone has all of it, the system splits the CPUs between
// the sandboxes that compete, and the agent holds each to its part of the memory while several run (MemoryShares).
type Limits struct {
	CPUs                float64 `json:"cpus"`
	MemoryMB            int     `json:"memory_mb"`
	MemoryReservationMB int     `json:"memory_reservation_mb"`
	// GoingRuns is how many runs, this one included, shared the host's memory when the agent last worked their parts
	// out: the agent's own, never a spec's. Zero where nothing is shared.
	GoingRuns int `json:"-"`
}

// Toolchain is what the repository manifest's toolchain says a sandbox needs.
type Toolchain struct {
	Runtimes map[string]string `json:"runtimes"`
	Secrets  []string          `json:"secrets"`
	Network  []string          `json:"network"`
}

// ParseSpec reads data as a run spec and refuses one a sandbox cannot be made from: without a run,
// a ticket or limits, or with a name that is not safe as a file or container name. The image is
// the driver's to require: a container needs one, a macOS user none.
func ParseSpec(data []byte) (Spec, error) {
	var spec Spec
	if err := json.Unmarshal(data, &spec); err != nil {
		return Spec{}, fmt.Errorf("the run spec is not JSON: %w", err)
	}
	if err := CheckName(spec.RunID); err != nil {
		return Spec{}, fmt.Errorf("the run spec's run_id: %w", err)
	}
	if err := CheckName(spec.SandboxKey()); err != nil {
		return Spec{}, fmt.Errorf("the run spec's sandbox key: %w", err)
	}
	if spec.Limits.CPUs <= 0 || spec.Limits.MemoryMB <= 0 {
		return Spec{}, errors.New("the run spec has no limits")
	}
	if adapter := spec.BrowserAdapter; adapter != nil {
		if err := CheckName(adapter.Name); err != nil {
			return Spec{}, fmt.Errorf("the run spec's browser adapter: %w", err)
		}
		if err := CheckName(adapter.Tree); err != nil {
			return Spec{}, fmt.Errorf("the run spec's browser adapter tree: %w", err)
		}
	}
	for _, name := range spec.SecretNames() {
		if !IsVariableName(name) {
			return Spec{}, fmt.Errorf("the run spec's secret %q is not a variable name", name)
		}
	}
	if spec.Limits.MemoryReservationMB < 0 || spec.Limits.MemoryReservationMB > spec.Limits.MemoryMB {
		return Spec{}, fmt.Errorf("the run spec reserves %d MB of memory of the %d MB it may use", spec.Limits.MemoryReservationMB, spec.Limits.MemoryMB)
	}
	return spec, nil
}

// SandboxKey names the run's sandbox: a pull request's run has one of its own, "run-<run_id>"; a
// ticket's runs share the ticket's, "<repo_key>-<issue_id>".
func (s Spec) SandboxKey() string {
	if s.Subject.Type == subjectPullRequest {
		return "run-" + s.RunID
	}
	if s.Ticket.RepoKey == "" || s.Ticket.IssueID == "" {
		return ""
	}
	return s.Ticket.RepoKey + "-" + s.Ticket.IssueID
}

// SecretNames are the credentials the spec names and the repository's secrets, sorted, each once:
// the variables the runner gets beside the run token.
func (s Spec) SecretNames() []string {
	seen := map[string]bool{}
	var names []string
	for _, name := range append(append([]string(nil), s.Credentials...), s.Manifest.Toolchain.Secrets...) {
		if !seen[name] {
			seen[name] = true
			names = append(names, name)
		}
	}
	sort.Strings(names)
	return names
}

// InternetAccessOpen is the internet access of a repository whose runs' sandboxes reach any host.
const InternetAccessOpen = "open"

// Allowlist is what the run's sandbox may reach (egress.Allowlist): the base, Symphony at the
// spec's api_url, the registries of the manifest's runtimes, then the spec's egress and the
// manifest's network, only as public hosts (egress.OnlyPublic: the repository chose those names);
// with open internet access, any public host besides (egress.AnyHost).
func (s Spec) Allowlist() []string {
	runtimes := make([]string, 0, len(s.Manifest.Toolchain.Runtimes))
	for runtime := range s.Manifest.Toolchain.Runtimes {
		runtimes = append(runtimes, runtime)
	}
	sort.Strings(runtimes)
	extra := append([]string(nil), s.Egress...)
	for _, host := range s.Manifest.Toolchain.Network {
		extra = append(extra, egress.OnlyPublic(strings.TrimSpace(host)))
	}
	if s.InternetAccess == InternetAccessOpen {
		extra = append(extra, egress.AnyHost)
	}
	return egress.Allowlist(s.APIURL, runtimes, extra)
}

var safeName = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_.-]*$`)

// CheckName refuses a name that is not safe as a file name and a Docker object's name.
func CheckName(name string) error {
	if !safeName.MatchString(name) || len(name) > 128 {
		return fmt.Errorf("%q is not a safe name", name)
	}
	return nil
}

var variableName = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*$`)

// IsVariableName says whether name is an environment variable's name.
func IsVariableName(name string) bool { return variableName.MatchString(name) }
