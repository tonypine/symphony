package status

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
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
	for _, want := range []string{`class="red">Symphony unreachable`, "unreachable: no route to host", "Running, heartbeat OkApplicationsUnknown", "Restarted the host VM · The host has not reported", "report: no route to host"} {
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
