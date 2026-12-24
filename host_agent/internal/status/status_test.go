package status

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
)

func board() *Board {
	b := NewBoard("0.3.0")
	b.Now = func() time.Time { return time.Date(2026, 12, 7, 12, 0, 0, 0, time.UTC) }
	return b
}

func TestSummary(t *testing.T) {
	up := Snapshot{SymphonyReachable: true, VM: VM{Exists: true, State: "Running"}, HostVM: &HostVM{SlotsUsed: 2}}
	cases := []struct {
		change func(*Snapshot)
		light  Light
		line   string
	}{
		{func(*Snapshot) {}, Green, "Host up · 2 runs"},
		{func(s *Snapshot) { s.HostVM.SlotsUsed = 1 }, Green, "Host up · 1 run"},
		{func(s *Snapshot) { s.HostVM = nil }, Green, "Host up · 0 runs"},
		{func(s *Snapshot) { s.SymphonyReachable = false }, Red, "Symphony unreachable"},
		{func(s *Snapshot) { s.Doing = "Restarting VM" }, Amber, "Restarting VM"},
		{func(s *Snapshot) { s.VM = VM{} }, Amber, "No host VM yet"},
		{func(s *Snapshot) { s.VM.State = "Off" }, Amber, "Host VM off"},
		{func(s *Snapshot) { s.HostVM.Status = "Recreating host" }, Amber, "Recreating host"},
		{func(s *Snapshot) { s.WaitingForPairing, s.SymphonyReachable = true, false }, Amber, "Not paired yet"},
		{func(s *Snapshot) { s.VM, s.Settings = VM{}, &channel.VMSettings{} }, Amber, "Choose the host VM's settings"},
		{func(s *Snapshot) { s.VM, s.Settings = VM{}, &channel.VMSettings{Current: &channel.Settings{}} }, Amber, "No host VM yet"},
		{func(s *Snapshot) { s.FirstVMDeleted, s.VM, s.HostVM = true, VM{}, nil }, Green, "No host VM"},
		{func(s *Snapshot) {
			s.FirstVMDeleted, s.VM, s.HostVM, s.OtherVMs = true, VM{}, nil, []OtherVM{{Name: "ios", HostVM: &HostVM{Status: "Making VM"}}}
		}, Amber, "ios: Making VM"},
	}
	for _, c := range cases {
		snapshot := up
		hostVM := *up.HostVM
		snapshot.HostVM = &hostVM
		c.change(&snapshot)
		if light, line := Summary(snapshot); light != c.light || line != c.line {
			t.Errorf("got %s %q, want %s %q", light, line, c.light, c.line)
		}
	}
}

// A VM that was deleted for good is on the page no more, whatever was last known of it.
func TestTheBoardForgetsADeletedVM(t *testing.T) {
	b := board()
	b.Reported(nil, &HostVM{HostID: "hst_1"})
	b.SawVM(VM{Exists: true, State: "Running"})
	b.SawVMError("the disk is in use")
	b.SawOtherVM("ios", VM{Exists: true})
	b.SawOtherVM("linux", VM{Exists: true})
	b.FirstVMDeleted()
	b.OtherVMDeleted("ios")
	s := b.Snapshot()
	if !s.FirstVMDeleted || s.VM.Exists || s.HostVM != nil || s.VMError != "" || len(s.OtherVMs) != 1 || s.OtherVMs[0].Name != "linux" {
		t.Fatalf("snapshot = %+v", s)
	}
	page := httptest.NewRecorder()
	b.Handler().ServeHTTP(page, httptest.NewRequest(http.MethodGet, "http://"+Address+"/", nil))
	if !strings.Contains(page.Body.String(), `<span class="label">Host VM</span><span class="value">deleted</span>`) {
		t.Fatalf("page:\n%s", page.Body)
	}
}

func TestTheBoardKeepsWhatHappened(t *testing.T) {
	b := board()
	b.Reported(nil, &HostVM{HostID: "hst_1", SlotsUsed: 1})
	b.SawVM(VM{Exists: true, State: "Running"})
	b.Doing("Restarting VM")
	for i := 0; i < maxEvents+5; i++ {
		b.Record(fmt.Sprintf("event %d", i), "")
	}
	fmt.Fprintf(b, "one\ntwo")
	fmt.Fprintf(b, " halves\n")
	for i := 0; i < maxLogLines; i++ {
		fmt.Fprintf(b, "line %d\n", i)
	}
	s := b.Snapshot()
	if !s.SymphonyReachable || s.HostVM.HostID != "hst_1" || s.Doing != "Restarting VM" || !s.LastReportAt.Equal(b.Now()) {
		t.Fatalf("snapshot = %+v", s)
	}
	if len(s.Events) != maxEvents || s.Events[0].Text != "event 5" {
		t.Fatalf("events = %d, first %q", len(s.Events), s.Events[0].Text)
	}
	if len(s.Log) != maxLogLines || s.Log[len(s.Log)-1] != fmt.Sprintf("line %d", maxLogLines-1) {
		t.Fatalf("log = %v", s.Log[len(s.Log)-3:])
	}
	s.HostVM.HostID = "changed"
	if b.Snapshot().HostVM.HostID != "hst_1" {
		t.Fatal("a snapshot is a copy")
	}

	b.Reported(errors.New("dial tcp: no route"), nil)
	s = b.Snapshot()
	if s.SymphonyReachable || s.SymphonyError != "dial tcp: no route" || s.HostVM == nil {
		t.Fatalf("an unreachable Symphony keeps what it last said: %+v", s)
	}
}

func TestThePageIsReadOnly(t *testing.T) {
	b := board()
	b.Reported(errors.New("no route to host"), nil)
	b.SawVM(VM{Exists: true, State: "Running", Heartbeat: "OkApplicationsUnknown"})
	b.Record("Restarted the host VM", "The host has not reported for 3 minutes while its machine does.")
	fmt.Fprintln(b, "report: no route to host")
	server := httptest.NewServer(b.Handler())
	defer server.Close()

	response, err := http.Get(server.URL + "/")
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(response.Body)
	for _, want := range []string{`class="dot red"></span>Symphony unreachable`, "unreachable: no route to host", "Running, heartbeat OkApplicationsUnknown", "Restarted the host VM · The host has not reported", "report: no route to host"} {
		if !strings.Contains(string(body), want) {
			t.Fatalf("missing %q in\n%s", want, body)
		}
	}

	response, _ = http.Get(server.URL + "/status.json")
	var snapshot Snapshot
	if err := json.NewDecoder(response.Body).Decode(&snapshot); err != nil || snapshot.VM.State != "Running" {
		t.Fatalf("snapshot = %+v, %v", snapshot, err)
	}

	response, _ = http.Post(server.URL+"/status.json", "application/json", nil)
	if response.StatusCode != http.StatusMethodNotAllowed {
		t.Fatalf("POST = %d", response.StatusCode)
	}
	response, _ = http.Post(server.URL+"/", "text/plain", nil)
	if response.StatusCode != http.StatusMethodNotAllowed {
		t.Fatalf("POST / = %d", response.StatusCode)
	}
	response, _ = http.Get(server.URL + "/other")
	if response.StatusCode != http.StatusNotFound {
		t.Fatalf("GET /other = %d", response.StatusCode)
	}
}

func TestThePageShowsTheSettingsAndLinksToTheSetupPage(t *testing.T) {
	b := board()
	page := func() string {
		server := httptest.NewServer(b.Handler())
		defer server.Close()
		response, err := http.Get(server.URL + "/")
		if err != nil {
			t.Fatal(err)
		}
		body, _ := io.ReadAll(response.Body)
		return string(body)
	}
	body := page()
	for _, absent := range []string{"/setup", "Host VM settings", "Recent events", "Last report"} {
		if strings.Contains(body, absent) {
			t.Fatalf("%q is drawn with nothing to show:\n%s", absent, body)
		}
	}
	if !strings.Contains(body, "var(--surface-window)") || !strings.Contains(body, `http-equiv="refresh"`) {
		t.Fatalf("the page has the shared look and refreshes:\n%s", body)
	}

	b.Setup = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { fmt.Fprint(w, "setup "+r.URL.Path) })
	b.WaitingForPairing(true)
	if body := page(); !strings.Contains(body, `class="dot amber"></span>Not paired yet`) || !strings.Contains(body, `href="/setup">Pair this machine`) {
		t.Fatalf("unpaired:\n%s", body)
	}
	b.WaitingForPairing(false)
	b.SawSettings(&channel.VMSettings{Current: &channel.Settings{CPUCores: 4, MemoryGB: 8, DiskGB: 60}})
	body = page()
	for _, want := range []string{"4 cores", "8 GB", "60 GB", `href="/setup">Change settings…`} {
		if !strings.Contains(body, want) {
			t.Fatalf("missing %q in\n%s", want, body)
		}
	}
	server := httptest.NewServer(b.Handler())
	defer server.Close()
	for _, path := range []string{"/setup", "/setup/pair"} {
		response, _ := http.Post(server.URL+path, "text/plain", nil)
		answer, _ := io.ReadAll(response.Body)
		if string(answer) != "setup "+path {
			t.Fatalf("%s = %q", path, answer)
		}
	}
	if snapshot := b.Snapshot(); snapshot.Settings.Current.CPUCores != 4 || snapshot.WaitingForPairing {
		t.Fatalf("snapshot = %+v", snapshot)
	}
}

func TestServeListensOnLoopbackOnly(t *testing.T) {
	b := board()
	for _, address := range []string{"0.0.0.0:0", ":0", "192.168.1.2:0", "localhost:0", "nonsense"} {
		if err := b.Serve(context.Background(), address); err == nil {
			t.Fatalf("%s is refused", address)
		}
	}

	listener, _ := net.Listen("tcp", "127.0.0.1:0")
	address := listener.Addr().String()
	if err := b.Serve(context.Background(), address); err == nil {
		t.Fatal("a port in use is an error")
	}
	listener.Close()

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error)
	go func() { done <- b.Serve(ctx, address) }()
	var response *http.Response
	var err error
	for i := 0; i < 50; i++ {
		if response, err = http.Get("http://" + address + "/status.json"); err == nil {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if err != nil || response.StatusCode != http.StatusOK {
		t.Fatalf("GET = %v, %v", response, err)
	}
	cancel()
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if Address != "127.0.0.1:47100" {
		t.Fatal("the page's address is the loopback")
	}
}

// The steps of making the host VM, and why it could not be made, are on the board for the
// installer's window; the stage ends when the agent is done with the VM.
func TestTheBoardKeepsTheHostVMsStageAndError(t *testing.T) {
	board := NewBoard("0.4.0")
	board.Doing("Creating VM")
	board.AtVMStage("downloading_image", 300, 700)
	board.SawVMError("the cloud image: offline")
	snapshot := board.Snapshot()
	if snapshot.VMStage == nil || *snapshot.VMStage != (VMStage{Name: "downloading_image", Done: 300, Total: 700}) || snapshot.VMError != "the cloud image: offline" {
		t.Fatalf("%+v", snapshot)
	}
	snapshot.VMStage.Done = 0
	if board.Snapshot().VMStage.Done != 300 {
		t.Fatal("a snapshot is a copy")
	}
	board.Doing("Restarting VM")
	if board.Snapshot().VMStage == nil {
		t.Fatal("another change keeps the stage")
	}
	board.Doing("")
	board.SawVMError("")
	if snapshot := board.Snapshot(); snapshot.VMStage != nil || snapshot.VMError != "" {
		t.Fatalf("%+v", snapshot)
	}
}

// The status page names the agent's own build by its program file's SHA-256: the installer replaces
// an agent whose build is not the one Symphony serves.
func TestTheBoardNamesTheAgentsBuild(t *testing.T) {
	path, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(data)
	if got := NewBoard("0.4.0").Snapshot().AgentDigest; got != hex.EncodeToString(sum[:]) {
		t.Fatalf("digest = %q", got)
	}
}
