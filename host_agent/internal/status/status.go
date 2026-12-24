// Package status is what a machine's agent shows on the machine itself: a read-only status page
// served on 127.0.0.1 only (no LAN or tailnet listener), beside the setup page (Board.Setup, where a
// person pairs the machine and chooses its host VM's settings), and the line and colour of the tray
// icon. It is kept by the agent as things happen, so it answers when Symphony does not: it is how a
// person at the machine sees that Symphony is unreachable. The page has the Mac app's look
// (webui).
package status

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"html/template"
	"io"
	"net"
	"net/http"
	"os"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/webui"
)

// Address is where the status page listens: the loopback interface only.
const Address = "127.0.0.1:47100"

// How much the board keeps.
const (
	maxEvents   = 50
	maxLogLines = 200
)

// Event is one thing the agent did, with Symphony's reason when Symphony asked for it.
type Event struct {
	At     time.Time `json:"at"`
	Text   string    `json:"text"`
	Reason string    `json:"reason,omitempty"`
}

// VM is the host VM as Hyper-V shows it.
type VM struct {
	// Looked: Hyper-V (or tart) answered. The rest says nothing when it did not.
	Looked         bool   `json:"looked"`
	Exists         bool   `json:"exists"`
	State          string `json:"state"`
	Heartbeat      string `json:"heartbeat"`
	GuestReachable bool   `json:"guest_reachable"`
	// LeftDisk: there is no VM, and a disk of one.
	LeftDisk bool `json:"left_disk,omitempty"`
}

// ForeignVM is the State reported for a VM under the host VM's name that was not made for this
// machine's pairing (its notes name another, which the agent keeps, or none, which it replaces): the
// agent holds it as none of its own.
const ForeignVM = "Foreign"

// UnfinishedVM is the State reported for a VM this machine's agent began and never finished: it makes it
// again.
const UnfinishedVM = "Unfinished"

// HostVM is what Symphony said of the host VM in its answer to the last report: the host's status
// beside its heartbeat, when its agent last reported and the run slots it holds.
type HostVM struct {
	HostID         string `json:"host_id"`
	Name           string `json:"name"`
	Status         string `json:"status"`
	LastReportedAt string `json:"last_reported_at"`
	SlotsUsed      int    `json:"slots_used"`
	// Recreate is what a recreate, or the VM's removal, erases; nil from a Symphony that does not say.
	Recreate *channel.Erasure `json:"recreate"`
}

// OtherVM is a host VM of the machine beside its first: its name, how the hypervisor shows it, what Symphony said of it and
// what the agent is doing to it now.
type OtherVM struct {
	Name   string  `json:"name"`
	VM     VM      `json:"vm"`
	HostVM *HostVM `json:"host_vm,omitempty"`
	Doing  string  `json:"doing,omitempty"`
}

// Snapshot is the board at one moment, as /status.json answers it.
type Snapshot struct {
	Version string `json:"version"`
	// AgentDigest is the SHA-256 (lowercase hex) of the agent's own program file: the installer
	// compares it with the build Symphony serves, and replaces an agent that differs. Empty when the
	// file cannot be read; an agent older than the field sends none.
	AgentDigest       string    `json:"agent_digest,omitempty"`
	SymphonyReachable bool      `json:"symphony_reachable"`
	SymphonyError     string    `json:"symphony_error,omitempty"`
	LastReportAt      time.Time `json:"last_report_at"`
	VM                VM        `json:"vm"`
	HostVM            *HostVM   `json:"host_vm,omitempty"`
	// FirstVMDeleted: a person deleted the machine's first VM from Symphony, and it is not made again.
	FirstVMDeleted bool `json:"first_vm_deleted,omitempty"`
	// OtherVMs are the machine's VMs beside the first; nil only from an agent older than the field.
	OtherVMs []OtherVM `json:"other_vms"`
	// Doing is what the agent is doing to the VM now ("Restarting VM"), empty when nothing.
	Doing string `json:"doing,omitempty"`
	// WaitingForPairing: the machine holds no identity yet and waits for a code on its setup page.
	WaitingForPairing bool `json:"waiting_for_pairing,omitempty"`
	// Settings is what Symphony last said of the host VM's settings; nil before it said anything.
	Settings *channel.VMSettings `json:"vm_settings,omitempty"`
	// VMStage is the step of making the host VM the agent is at, while it makes one; nil otherwise.
	VMStage *VMStage `json:"vm_stage,omitempty"`
	// VMError is why the host VM could not be prepared last time, until it is; the agent tries
	// again by itself.
	VMError string `json:"vm_error,omitempty"`
	// HostVMReported: the host VM's own agent has reported to Symphony since the agent made the VM
	// (or, for a VM made before it started, since it started), as Symphony's answers show it.
	HostVMReported bool     `json:"host_vm_reported,omitempty"`
	Events         []Event  `json:"events"`
	Log            []string `json:"log"`
}

// VMStage is a step of making the host VM (hyperv.StagePrepare, StageImage, StageCreate) and, while the
// cloud image downloads, its bytes so far and in all (Total 0 when unknown).
type VMStage struct {
	Name  string `json:"name"`
	Done  int64  `json:"done,omitempty"`
	Total int64  `json:"total,omitempty"`
}

// Board is the agent's status, kept as things happen. Its Write takes the agent's log lines.
type Board struct {
	Now func() time.Time
	// Setup is the setup page, served beside the status page under /setup; nil serves none.
	Setup http.Handler

	mu       sync.Mutex
	snapshot Snapshot
	partial  string
}

// NewBoard is an empty board for the agent at version.
func NewBoard(version string) *Board {
	return &Board{Now: time.Now, snapshot: Snapshot{Version: version, OtherVMs: []OtherVM{}, Events: []Event{}, Log: []string{}}}
}

// Reported records a report's outcome: Symphony answered (with what it knows of the host VM), or
// could not be reached.
func (b *Board) Reported(err error, hostVM *HostVM) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if err != nil {
		b.snapshot.SymphonyReachable, b.snapshot.SymphonyError = false, err.Error()
		return
	}
	b.snapshot.SymphonyReachable, b.snapshot.SymphonyError = true, ""
	b.snapshot.LastReportAt = b.Now()
	b.snapshot.HostVM = hostVM
}

// WaitingForPairing records whether the machine waits for a pairing code.
func (b *Board) WaitingForPairing(waiting bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.snapshot.WaitingForPairing = waiting
}

// SawSettings records what Symphony said of the host VM's settings.
func (b *Board) SawSettings(settings *channel.VMSettings) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.snapshot.Settings = settings
}

// SawVM records the VM's state.
func (b *Board) SawVM(vm VM) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.snapshot.VM = vm
}

// FirstVMDeleted records that the machine's first VM was deleted for good: nothing is shown of it any more.
func (b *Board) FirstVMDeleted() {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.snapshot.FirstVMDeleted = true
	b.snapshot.VM, b.snapshot.HostVM, b.snapshot.Settings = VM{}, nil, nil
	b.snapshot.Doing, b.snapshot.VMStage, b.snapshot.VMError, b.snapshot.HostVMReported = "", nil, "", false
}

// OtherVMDeleted forgets the VM called name, which was deleted for good.
func (b *Board) OtherVMDeleted(name string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.snapshot.OtherVMs = slices.DeleteFunc(b.snapshot.OtherVMs, func(other OtherVM) bool { return other.Name == name })
}

// SawOtherVM records the state of the VM called name, one beside the machine's first.
func (b *Board) SawOtherVM(name string, vm VM) {
	b.changeOtherVM(name, func(other *OtherVM) { other.VM = vm })
}

// HeardOfOtherVM records what Symphony said of the VM called name.
func (b *Board) HeardOfOtherVM(name string, hostVM *HostVM) {
	b.changeOtherVM(name, func(other *OtherVM) { other.HostVM = hostVM })
}

// DoingToOther records what the agent does to the VM called name now; empty when it is done.
func (b *Board) DoingToOther(name, doing string) {
	b.changeOtherVM(name, func(other *OtherVM) { other.Doing = doing })
}

func (b *Board) changeOtherVM(name string, change func(*OtherVM)) {
	b.mu.Lock()
	defer b.mu.Unlock()
	for i := range b.snapshot.OtherVMs {
		if b.snapshot.OtherVMs[i].Name == name {
			change(&b.snapshot.OtherVMs[i])
			return
		}
	}
	other := OtherVM{Name: name}
	change(&other)
	b.snapshot.OtherVMs = append(b.snapshot.OtherVMs, other)
}

// Doing records what the agent does to the VM now; empty when it is done, which ends its stage too.
func (b *Board) Doing(doing string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.snapshot.Doing = doing
	if doing == "" {
		b.snapshot.VMStage = nil
	}
}

// AtVMStage records the step of making the host VM the agent is at (hyperv.VM's Stage).
func (b *Board) AtVMStage(name string, done, total int64) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.snapshot.VMStage = &VMStage{Name: name, Done: done, Total: total}
}

// SawVMError records why the host VM could not be prepared; empty once it was.
func (b *Board) SawVMError(text string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.snapshot.VMError = text
}

// SawHostVMReport records whether the host VM's agent has reported since the VM was made.
func (b *Board) SawHostVMReport(reported bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.snapshot.HostVMReported = reported
}

// Record adds an event, with Symphony's reason when it has one; the oldest go past maxEvents.
func (b *Board) Record(text, reason string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.snapshot.Events = append(b.snapshot.Events, Event{At: b.Now(), Text: text, Reason: reason})
	if extra := len(b.snapshot.Events) - maxEvents; extra > 0 {
		b.snapshot.Events = b.snapshot.Events[extra:]
	}
}

// Write keeps the agent's log lines, the last maxLogLines of them.
func (b *Board) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	text := b.partial + string(p)
	lines := strings.Split(text, "\n")
	b.partial = lines[len(lines)-1]
	b.snapshot.Log = append(b.snapshot.Log, lines[:len(lines)-1]...)
	if extra := len(b.snapshot.Log) - maxLogLines; extra > 0 {
		b.snapshot.Log = b.snapshot.Log[extra:]
	}
	return len(p), nil
}

// ExecutableDigest is the SHA-256 of the running program's file, read once.
var ExecutableDigest = sync.OnceValue(func() string {
	path, err := os.Executable()
	if err != nil {
		return ""
	}
	file, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer file.Close()
	hash := sha256.New()
	if _, err := io.Copy(hash, file); err != nil {
		return ""
	}
	return hex.EncodeToString(hash.Sum(nil))
})

// Snapshot is the board now, a copy.
func (b *Board) Snapshot() Snapshot {
	digest := ExecutableDigest()
	b.mu.Lock()
	defer b.mu.Unlock()
	snapshot := b.snapshot
	snapshot.AgentDigest = digest
	snapshot.Events = append([]Event{}, b.snapshot.Events...)
	snapshot.Log = append([]string{}, b.snapshot.Log...)
	snapshot.OtherVMs = append([]OtherVM{}, b.snapshot.OtherVMs...)
	if b.snapshot.HostVM != nil {
		hostVM := *b.snapshot.HostVM
		snapshot.HostVM = &hostVM
	}
	if b.snapshot.VMStage != nil {
		stage := *b.snapshot.VMStage
		snapshot.VMStage = &stage
	}
	return snapshot
}

// Light is the tray icon's colour.
type Light string

// The tray's colours.
const (
	Green Light = "green"
	Amber Light = "amber"
	Red   Light = "red"
)

// Summary is the tray's colour and its one-line hover for snapshot.
func Summary(snapshot Snapshot) (Light, string) {
	switch {
	case snapshot.WaitingForPairing:
		return Amber, "Not paired yet"
	case !snapshot.SymphonyReachable:
		return Red, "Symphony unreachable"
	case snapshot.Doing != "":
		return Amber, snapshot.Doing
	case snapshot.FirstVMDeleted && len(snapshot.OtherVMs) == 0:
		return Green, "No host VM"
	case snapshot.FirstVMDeleted:
		// The others say how the machine is.
	case !snapshot.VM.Exists && snapshot.Settings != nil && snapshot.Settings.Current == nil:
		return Amber, "Choose the host VM's settings"
	case !snapshot.VM.Exists:
		return Amber, "No host VM yet"
	case snapshot.VM.State != "Running":
		return Amber, "Host VM " + strings.ToLower(snapshot.VM.State)
	case snapshot.HostVM != nil && snapshot.HostVM.Status != "":
		return Amber, snapshot.HostVM.Status
	}
	runs := 0
	if snapshot.HostVM != nil {
		runs = snapshot.HostVM.SlotsUsed
	}
	for _, other := range snapshot.OtherVMs {
		switch {
		case other.Doing != "":
			return Amber, other.Name + ": " + other.Doing
		case other.HostVM == nil:
		case other.HostVM.Status != "":
			return Amber, other.Name + ": " + other.HostVM.Status
		default:
			runs += other.HostVM.SlotsUsed
		}
	}
	if runs == 1 {
		return Green, "Host up · 1 run"
	}
	return Green, fmt.Sprintf("Host up · %d runs", runs)
}

// Handler is the read-only page, GET / (HTML) and GET /status.json, and the setup page under
// /setup when the board has one; nothing else.
func (b *Board) Handler() http.Handler {
	mux := http.NewServeMux()
	if b.Setup != nil {
		mux.Handle("/setup", b.Setup)
		mux.Handle("/setup/", b.Setup)
	}
	mux.HandleFunc("/status.json", func(w http.ResponseWriter, r *http.Request) {
		if !readOnly(w, r) {
			return
		}
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(b.Snapshot())
	})
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if !readOnly(w, r) {
			return
		}
		if r.URL.Path != "/" {
			http.NotFound(w, r)
			return
		}
		snapshot := b.Snapshot()
		light, line := Summary(snapshot)
		var body strings.Builder
		_ = page.Execute(&body, struct {
			Snapshot
			Light    Light
			Line     string
			HasSetup bool
		}{snapshot, light, line, b.Setup != nil})
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		_ = webui.Render(w, webui.Page{Title: "Symphony agent", Body: template.HTML(body.String()), Refresh: true})
	})
	return mux
}

func readOnly(w http.ResponseWriter, r *http.Request) bool {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", "GET, HEAD")
		http.Error(w, "read only", http.StatusMethodNotAllowed)
		return false
	}
	return true
}

// Serve serves the page on address (Address in the agent), which must be a loopback address,
// until ctx ends.
func (b *Board) Serve(ctx context.Context, address string) error {
	host, _, err := net.SplitHostPort(address)
	if err != nil {
		return err
	}
	if ip := net.ParseIP(host); ip == nil || !ip.IsLoopback() {
		return fmt.Errorf("the status page listens on a loopback address only, not %q", address)
	}
	listener, err := net.Listen("tcp", address)
	if err != nil {
		return err
	}
	server := &http.Server{Handler: b.Handler(), ReadHeaderTimeout: 5 * time.Second}
	go func() {
		<-ctx.Done()
		server.Close()
	}()
	if err := server.Serve(listener); !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}

// page is the status page's body: the summary, the machine, the host VM's settings, the events
// and the log, each drawn only when it has something.
var page = template.Must(template.New("status").Parse(`<h1><span class="dot {{.Light}}"></span>{{.Line}}</h1>
{{if .WaitingForPairing}}{{if .HasSetup}}<div class="actions"><a class="btn btn-primary" href="/setup">Pair this machine</a></div>{{end}}{{end}}
<section class="group"><h2>Machine</h2><div class="card">
<div class="row"><span class="label">Symphony</span><span class="value{{if not .SymphonyReachable}} problem{{end}}">{{if .SymphonyReachable}}reachable{{else}}unreachable{{if .SymphonyError}}: {{.SymphonyError}}{{end}}{{end}}</span></div>
{{if not .LastReportAt.IsZero}}<div class="row"><span class="label">Last report</span><span class="value">{{.LastReportAt.Format "2006-01-02 15:04:05"}}</span></div>{{end}}
<div class="row"><span class="label">Host VM</span><span class="value">{{if .VM.Exists}}{{.VM.State}}, heartbeat {{.VM.Heartbeat}}, guest {{if .VM.GuestReachable}}answers{{else}}does not answer{{end}}{{else if .FirstVMDeleted}}deleted{{else}}none{{end}}</span></div>
{{with .HostVM}}<div class="row"><span class="label">Host agent</span><span class="value">{{if .LastReportedAt}}last reported {{.LastReportedAt}}{{else}}never reported{{end}}{{if .Status}} · {{.Status}}{{end}}</span></div>{{end}}
{{range .OtherVMs}}<div class="row"><span class="label">{{.Name}}</span><span class="value">{{if .VM.Exists}}{{.VM.State}}{{else}}none{{end}}{{with .HostVM}}{{if .Status}} · {{.Status}}{{end}}{{end}}</span></div>
{{end}}<div class="row"><span class="label">Agent</span><span class="mono">{{.Version}}</span></div>
</div></section>
{{with .Settings}}{{with .Current}}<section class="group"><h2>Host VM settings</h2><div class="card">
<div class="row"><span class="label">CPU</span><span class="value">{{.CPUCores}} cores</span></div>
<div class="row"><span class="label">Memory</span><span class="value">{{.MemoryGB}} GB</span></div>
<div class="row"><span class="label">Disk</span><span class="value">{{.DiskGB}} GB</span></div>
</div></section>{{end}}{{end}}
{{if .HasSetup}}{{if not .WaitingForPairing}}<div class="actions"><a class="btn" href="/setup">Change settings…</a></div>{{end}}{{end}}
{{if .Events}}<section class="group"><h2>Recent events</h2><div class="card">
{{range .Events}}<div class="row"><span class="mono">{{.At.Format "15:04:05"}}</span><span class="label">{{.Text}}{{if .Reason}} · {{.Reason}}{{end}}</span></div>
{{end}}</div></section>{{end}}
{{if .Log}}<section class="group"><h2>Log</h2><div class="card"><pre class="log">{{range .Log}}{{.}}
{{end}}</pre></div></section>{{end}}
`))
