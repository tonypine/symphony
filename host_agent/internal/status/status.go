// Package status is what a machine's agent shows on the machine itself: a read-only status page
// served on 127.0.0.1 only (no LAN or tailnet listener), and the line and colour of the tray icon.
// It is kept by the agent as things happen, so it answers when Symphony does not: it is how a person
// at the machine sees that Symphony is unreachable.
package status

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"html/template"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"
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
	Exists         bool   `json:"exists"`
	State          string `json:"state"`
	Heartbeat      string `json:"heartbeat"`
	GuestReachable bool   `json:"guest_reachable"`
}

// HostVM is what Symphony said of the host VM in its answer to the last report: the host's status
// beside its heartbeat, when its agent last reported and the run slots it holds.
type HostVM struct {
	HostID         string `json:"host_id"`
	Name           string `json:"name"`
	Status         string `json:"status"`
	LastReportedAt string `json:"last_reported_at"`
	SlotsUsed      int    `json:"slots_used"`
}

// Snapshot is the board at one moment, as /status.json answers it.
type Snapshot struct {
	Version           string    `json:"version"`
	SymphonyReachable bool      `json:"symphony_reachable"`
	SymphonyError     string    `json:"symphony_error,omitempty"`
	LastReportAt      time.Time `json:"last_report_at"`
	VM                VM        `json:"vm"`
	HostVM            *HostVM   `json:"host_vm,omitempty"`
	// Doing is what the agent is doing to the VM now ("Restarting VM"), empty when nothing.
	Doing  string   `json:"doing,omitempty"`
	Events []Event  `json:"events"`
	Log    []string `json:"log"`
}

// Board is the agent's status, kept as things happen. Its Write takes the agent's log lines.
type Board struct {
	Now func() time.Time

	mu       sync.Mutex
	snapshot Snapshot
	partial  string
}

// NewBoard is an empty board for the agent at version.
func NewBoard(version string) *Board {
	return &Board{Now: time.Now, snapshot: Snapshot{Version: version, Events: []Event{}, Log: []string{}}}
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

// SawVM records the VM's state.
func (b *Board) SawVM(vm VM) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.snapshot.VM = vm
}

// Doing records what the agent does to the VM now; empty when it is done.
func (b *Board) Doing(doing string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.snapshot.Doing = doing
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

// Snapshot is the board now, a copy.
func (b *Board) Snapshot() Snapshot {
	b.mu.Lock()
	defer b.mu.Unlock()
	snapshot := b.snapshot
	snapshot.Events = append([]Event{}, b.snapshot.Events...)
	snapshot.Log = append([]string{}, b.snapshot.Log...)
	if b.snapshot.HostVM != nil {
		hostVM := *b.snapshot.HostVM
		snapshot.HostVM = &hostVM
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
	case !snapshot.SymphonyReachable:
		return Red, "Symphony unreachable"
	case snapshot.Doing != "":
		return Amber, snapshot.Doing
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
	if runs == 1 {
		return Green, "Host up · 1 run"
	}
	return Green, fmt.Sprintf("Host up · %d runs", runs)
}

// Handler is the read-only page: GET / (HTML) and GET /status.json; nothing else.
func (b *Board) Handler() http.Handler {
	mux := http.NewServeMux()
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
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		page.Execute(w, struct {
			Snapshot
			Light Light
			Line  string
		}{snapshot, light, line})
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

var page = template.Must(template.New("status").Parse(`<!doctype html>
<html><head><meta charset="utf-8"><meta http-equiv="refresh" content="5"><title>Symphony agent</title>
<style>
body { font: 14px -apple-system, "Segoe UI", sans-serif; margin: 24px; color: #222; }
h1 { font-size: 18px; } h2 { font-size: 15px; margin-top: 24px; }
.green { color: #1a7f37; } .amber { color: #9a6700; } .red { color: #cf222e; }
td { padding: 2px 12px 2px 0; vertical-align: top; } pre { background: #f6f8fa; padding: 8px; overflow: auto; }
</style></head><body>
<h1 class="{{.Light}}">{{.Line}}</h1>
<table>
<tr><td>Symphony</td><td>{{if .SymphonyReachable}}reachable{{else}}unreachable{{if .SymphonyError}}: {{.SymphonyError}}{{end}}{{end}}</td></tr>
<tr><td>Last report</td><td>{{if .LastReportAt.IsZero}}none yet{{else}}{{.LastReportAt.Format "2006-01-02 15:04:05"}}{{end}}</td></tr>
<tr><td>Host VM</td><td>{{if .VM.Exists}}{{.VM.State}}, heartbeat {{.VM.Heartbeat}}, guest {{if .VM.GuestReachable}}answers{{else}}does not answer{{end}}{{else}}none{{end}}</td></tr>
{{with .HostVM}}<tr><td>Host agent</td><td>{{if .LastReportedAt}}last reported {{.LastReportedAt}}{{else}}never reported{{end}}{{if .Status}} · {{.Status}}{{end}}</td></tr>{{end}}
<tr><td>Agent</td><td>{{.Version}}</td></tr>
</table>
<h2>Recent events</h2>
<table>{{range .Events}}<tr><td>{{.At.Format "15:04:05"}}</td><td>{{.Text}}{{if .Reason}} · {{.Reason}}{{end}}</td></tr>{{else}}<tr><td>None yet.</td></tr>{{end}}</table>
<h2>Log</h2>
<pre>{{range .Log}}{{.}}
{{end}}</pre>
</body></html>
`))
