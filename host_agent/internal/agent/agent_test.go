package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/apply"
	"github.com/tonypine/symphony/host_agent/internal/hostvm"
	"github.com/tonypine/symphony/host_agent/internal/machine"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/state"
)

type figures struct{}

func (figures) Read() machine.Figures { return machine.Figures{VCPU: 4, RAMGB: 8} }

// symphony is a fake agent channel: it enrols once, serves the manifest it holds and keeps the
// reports; its command stream sends the commands it holds and keeps the acks.
type symphony struct {
	mu       sync.Mutex
	enrolled int
	manifest string
	// manifestStatus is what the manifest is answered with, 200 when 0.
	manifestStatus int
	reports        []manifest.Report
	secrets        []string
	commands       string
	acks           []string
	// kind is what the agent enrolled as; hostVM is the report's answer for a machine, and
	// vmEnrolments counts the host VM's enrolments.
	kind   string
	hostVM string
	// hostVMs is the report's answer for a machine with several VMs, and enrolledVMs the VM each enrolment named.
	hostVMs      string
	enrolledVMs  []string
	vmEnrolments int
	// vmPlatform is the platform the last host VM enrolment was asked for.
	vmPlatform string
	// vmMakings are what each enrolment was asked for ("create", "recreate vms_1"), and keepVM, when set,
	// why Symphony has the VM kept.
	vmMakings []string
	keepVM    string
	// beforeTheQuestion is a Symphony that answers any ask for the enrolment.
	beforeTheQuestion bool
	// installerSHA256 is the installer's digest Symphony answers a report with.
	installerSHA256 string
	// pairings are the pairing requests' bodies; vmSettings is what Symphony answers of the host
	// VM's settings (at pairing, to a report, to a change) and changes the changes it was asked.
	pairings   []map[string]any
	vmSettings string
	changes    []map[string]any
	// claudeCode is the Claude Code pin Symphony answers a report with.
	claudeCode string
	// holdReport, when set, is what the first report waits for before Symphony has it.
	holdReport chan struct{}
	reported   atomic.Int32
	// vmLimits are the host's limits Symphony answers a report with.
	vmLimits string
	// jobVM is what Symphony answers a machine's report with of its job VM; answer, when set, is the whole answer.
	jobVM, answer string
	// pullCredential is the status Symphony answers a deploy's ask for the pull credential with, 200 when
	// zero; pulls are the asks and what was told of a refused credential, and readings the answers to its
	// readings, by request.
	pullCredential int
	pulls          []string
	readings       map[string]string
}

func (s *symphony) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path == "/agent/commands" {
		// Held open until the agent goes, without the lock, so the acks can come.
		w.Header().Set("Content-Type", "text/event-stream")
		s.mu.Lock()
		_, _ = w.Write([]byte(s.commands))
		s.mu.Unlock()
		w.(http.Flusher).Flush()
		<-r.Context().Done()
		return
	}
	if r.URL.Path == "/agent/report" && s.reported.Add(1) == 1 && s.holdReport != nil {
		<-s.holdReport
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if r.URL.Path == "/agent/enrol" {
		var body map[string]string
		_ = json.NewDecoder(r.Body).Decode(&body)
		if body["token"] != "sec_t.x" || s.enrolled > 0 {
			w.WriteHeader(http.StatusUnauthorized)
			_, _ = w.Write([]byte(`{"error":{"code":"enrolment_token_used","message":"used"}}`))
			return
		}
		s.enrolled++
		s.kind = body["kind"]
		_, _ = w.Write([]byte(`{"host_id":"hst_1","agent_credential":"agc_1.secret"}`))
		return
	}
	if r.URL.Path == "/agent/pairing" {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		s.pairings = append(s.pairings, body)
		if body["code"] != "K7MP-2XQD" {
			w.WriteHeader(http.StatusUnprocessableEntity)
			_, _ = w.Write([]byte(`{"error":{"code":"unknown","message":"Symphony knows no such code."}}`))
			return
		}
		_, _ = w.Write([]byte(`{"host_id":"hst_machine","agent_credential":"agc_1.secret","vm_settings":` + s.settingsAnswer() + `}`))
		return
	}
	if r.Header.Get("Authorization") != "Bearer agc_1.secret" {
		w.WriteHeader(http.StatusUnauthorized)
		return
	}
	switch r.URL.Path {
	case "/agent/manifest":
		if s.manifestStatus != 0 {
			w.WriteHeader(s.manifestStatus)
		}
		_, _ = w.Write([]byte(s.manifest))
	case "/agent/secrets":
		name := r.URL.Query().Get("name")
		if run := r.URL.Query().Get("run_id"); run != "" {
			name = run + " " + name
		}
		s.secrets = append(s.secrets, name)
		_, _ = w.Write([]byte(`{"value":"pw"}`))
	case "/agent/host_vm/enrolment":
		s.vmEnrolments++
		var body map[string]string
		_ = json.NewDecoder(r.Body).Decode(&body)
		s.vmPlatform = body["platform"]
		s.vmMakings = append(s.vmMakings, strings.TrimSpace(body["making"]+" "+body["step_id"]))
		if s.keepVM != "" {
			w.WriteHeader(http.StatusConflict)
			_ = json.NewEncoder(w).Encode(map[string]any{"error": map[string]string{"code": "keep_host_vm", "message": s.keepVM}})
			return
		}
		s.enrolledVMs = append(s.enrolledVMs, body["name"]+" "+body["host_id"])
		if body["name"] != hostvm.FirstName {
			_, _ = fmt.Fprintf(w, `{"host_id":%q,"user_data":%q,"allowed":true}`, "hst_"+body["name"], "#for "+body["name"])
			return
		}
		_, _ = fmt.Fprintf(w, `{"host_id":"hst_vm","user_data":"#cloud-config\n","allowed":%t}`, !s.beforeTheQuestion)
	case "/agent/image_pull_credential":
		s.pulls = append(s.pulls, "asked for "+r.URL.Query().Get("deploy_id"))
		if s.pullCredential != 0 {
			w.WriteHeader(s.pullCredential)
			_, _ = w.Write([]byte(`{"error":{"code":"no_credential","message":"Symphony has no image pull credential."}}`))
			return
		}
		_, _ = w.Write([]byte(`{"username":"puller","token":"fake-token","set_at":"2026-12-08T09:00:00Z"}`))
	case "/agent/image_pull_credential/refused":
		body, _ := io.ReadAll(r.Body)
		s.pulls = append(s.pulls, "refused "+string(bytes.TrimSpace(body)))
		_, _ = w.Write([]byte(`{"refused":true}`))
	case "/agent/readings/hrd_1", "/agent/readings/hrd_2", "/agent/readings/hrd_3", "/agent/data_copies/cpy_1/end":
		body, _ := io.ReadAll(r.Body)
		if s.readings == nil {
			s.readings = map[string]string{}
		}
		s.readings[strings.TrimPrefix(r.URL.Path, "/agent/readings/")] = string(bytes.TrimSpace(body))
	case "/agent/github_runners/rnr_1/configuration":
		_, _ = w.Write([]byte(`{"configuration":"works-once"}`))
	case "/agent/commands/41/ack", "/agent/commands/42/ack", "/agent/commands/43/ack":
		s.acks = append(s.acks, r.URL.Path)
	case "/agent/report":
		var report manifest.Report
		_ = json.NewDecoder(r.Body).Decode(&report)
		s.reports = append(s.reports, report)
		switch {
		case s.answer != "":
			_, _ = w.Write([]byte(s.answer))
		case s.jobVM != "":
			_, _ = w.Write([]byte(`{"job_vm":` + s.jobVM + `}`))
		case s.hostVMs != "":
			_, _ = w.Write([]byte(`{"host_vms":` + s.hostVMs + `}`))
		case s.hostVM != "":
			_, _ = w.Write([]byte(`{"host_vm":` + s.hostVM + `}`))
		case s.vmSettings != "":
			_, _ = w.Write([]byte(`{"vm_settings":` + s.vmSettings + `}`))
		case s.installerSHA256 != "":
			_, _ = w.Write([]byte(`{"installer_sha256":"` + s.installerSHA256 + `"}`))
		case s.vmLimits != "":
			_, _ = w.Write([]byte(`{"vm_limits":` + s.vmLimits + `}`))
		case s.claudeCode != "":
			_, _ = w.Write([]byte(`{"claude_code":` + s.claudeCode + `}`))
		default:
			_, _ = w.Write([]byte(`{}`))
		}
	case "/agent/vm_settings":
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		s.changes = append(s.changes, body)
		if body["disk_gb"] == float64(10) {
			w.WriteHeader(http.StatusUnprocessableEntity)
			_, _ = w.Write([]byte(`{"error":{"code":"invalid_settings","message":"Disk must be from 100 to 480 GB."}}`))
			return
		}
		s.vmSettings = `{"current":{"cpu_cores":4,"memory_gb":8,"disk_gb":120},"wanted":null,"failed":"","limits":{},"suggested":{"cpu_cores":4,"memory_gb":8,"disk_gb":100}}`
		_, _ = w.Write([]byte(`{"vm_settings":` + s.vmSettings + `}`))
	}
}

func (s *symphony) settingsAnswer() string {
	if s.vmSettings == "" {
		return "null"
	}
	return s.vmSettings
}

type docker struct {
	ps string
	// containers is what docker lists on the host outside Compose's own commands.
	containers string
	fail       bool
	// hold, when set, keeps every command but ps waiting until it closes or its context ends, as
	// an image pull that takes long.
	hold chan struct{}
}

func (d *docker) run(ctx context.Context, _ string, args ...string) ([]byte, error) {
	if args[0] == "ps" {
		return []byte(d.containers), nil
	}
	if args[0] == "volume" {
		return nil, nil
	}
	if args[3] == "ps" {
		return []byte(d.ps), nil
	}
	if d.hold != nil {
		select {
		case <-d.hold:
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	if d.fail {
		return []byte("pull access denied"), errors.New("exit status 1")
	}
	return nil, nil
}

const oneProject = `{"id":"hmf_1","projects":[{"name":"cycle-dev","services":["redis"],"files":{"compose.yml":"{}"},"secrets":[{"name":"cycle/dev/REDIS_PASSWORD","file":"secrets/redis_password"}]}]}`

func setup(t *testing.T, fake *symphony, d *docker) (*Agent, *bytes.Buffer) {
	t.Helper()
	server := httptest.NewServer(fake)
	t.Cleanup(server.Close)
	config := t.TempDir()
	_ = os.WriteFile(filepath.Join(config, "url"), []byte(server.URL+"/agent\n"), 0o644)
	_ = os.WriteFile(filepath.Join(config, "enrolment-token"), []byte("sec_t.x\n"), 0o600)
	var logs bytes.Buffer
	return &Agent{
		ConfigDir: config, StateDir: t.TempDir(), Interval: 10 * time.Millisecond, Version: "0.1.0",
		Hostname: func() (string, error) { return "vm", nil }, Docker: d.run, Machine: figures{}, Log: log.New(&logs, "", 0),
	}, &logs
}

func TestTheAgentEnrolsOnceThenConvergesAndReports(t *testing.T) {
	fake := &symphony{manifest: oneProject}
	d := &docker{ps: `{"Service":"redis","State":"running","Health":"healthy"}`}
	a, _ := setup(t, fake, d)

	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(a.ConfigDir, "enrolment-token")); !os.IsNotExist(err) {
		t.Fatal("the spent token is still there")
	}
	if enrolled, ok, _ := state.Load(a.StateDir); !ok || enrolled.HostID != "hst_1" {
		t.Fatalf("enrolled = %+v", enrolled)
	}

	a.Pass(context.Background())
	a.Pass(context.Background())

	if len(fake.reports) != 3 {
		t.Fatalf("reports = %+v", fake.reports)
	}
	applying, live := fake.reports[0], fake.reports[1]
	if applying.Status != "applying" || applying.HostManifestID != "hmf_1" {
		t.Fatalf("first = %+v", applying)
	}
	if live.Status != "live" || live.Services["cycle-dev/redis"] != "healthy" || live.Machine.VCPU != 4 || live.AgentVersion != "0.1.0" || live.AgentStartedAt == "" || live.HostVM != nil {
		t.Fatalf("second = %+v", live)
	}
	// The second pass of the same manifest says nothing new and reads no secret again.
	if fake.reports[2].Status != "live" || len(fake.secrets) != 1 {
		t.Fatalf("third = %+v, secrets %v", fake.reports[2], fake.secrets)
	}

	// A restart keeps the identity: no second enrolment.
	again, _ := setup(t, fake, d)
	again.StateDir = a.StateDir
	_ = os.Remove(filepath.Join(again.ConfigDir, "enrolment-token"))
	if err := again.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	if fake.enrolled != 1 {
		t.Fatalf("enrolled %d times", fake.enrolled)
	}
}

// A Symphony that serves hosts with its own CA: the agent enrols, reads its manifest and reports
// over HTTPS trusting the CA its installer wrote to ca.pem; with no ca.pem it cannot.
func TestTheAgentTrustsSymphonysOwnCAFromItsConfigFolder(t *testing.T) {
	fake := &symphony{manifest: oneProject}
	d := &docker{ps: `{"Service":"redis","State":"running","Health":"healthy"}`}
	server := httptest.NewTLSServer(fake)
	t.Cleanup(server.Close)
	a, logs := setup(t, fake, d)
	_ = os.WriteFile(filepath.Join(a.ConfigDir, "url"), []byte(server.URL+"/agent\n"), 0o644)

	untrusting := &Agent{ConfigDir: a.ConfigDir, StateDir: t.TempDir(), Interval: a.Interval, Version: a.Version, Hostname: a.Hostname, Log: a.Log}
	if err := untrusting.Start(ctxWithTimeout(t)); err == nil || fake.enrolled != 0 {
		t.Fatalf("enrolled with a CA it does not trust: %v", err)
	}

	ca := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: server.Certificate().Raw})
	_ = os.WriteFile(filepath.Join(a.ConfigDir, "ca.pem"), ca, 0o644)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	a.Pass(context.Background())
	if fake.enrolled != 1 || len(fake.reports) == 0 || !strings.Contains(logs.String(), "trusting Symphony's CA") {
		t.Fatalf("enrolled %d, reports %d, log %s", fake.enrolled, len(fake.reports), logs)
	}
	response, err := a.commandStream.HTTP.Get(server.URL + "/agent/manifest")
	if err != nil {
		t.Fatalf("the command stream does not trust the CA: %v", err)
	}
	response.Body.Close()
}

// ctxWithTimeout ends an enrolment that retries a refused handshake.
func ctxWithTimeout(t *testing.T) context.Context {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	t.Cleanup(cancel)
	return ctx
}

func TestAFailedApplyIsReportedWithItsCause(t *testing.T) {
	fake := &symphony{manifest: oneProject}
	a, _ := setup(t, fake, &docker{fail: true})
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	a.Pass(context.Background())
	last := fake.reports[len(fake.reports)-1]
	if last.Status != "failed" || !strings.Contains(last.Error, "pull access denied") {
		t.Fatalf("report = %+v", last)
	}
}

func TestStatusFollowsTheServices(t *testing.T) {
	cases := []struct {
		services map[string]string
		status   string
		cause    string
	}{
		{map[string]string{"p/a": apply.Healthy, "p/b": apply.Running}, "live", ""},
		{map[string]string{"p/a": apply.Healthy, "p/b": apply.Starting}, "applying", ""},
		{map[string]string{"p/b": apply.Stopped, "p/a": apply.Unhealthy, "p/c": apply.Starting}, "failed", "p/a is unhealthy, p/b is stopped"},
		{map[string]string{"p/a": apply.Healthy, "p/migrate": apply.Finished}, "live", ""},
		{map[string]string{}, "live", ""},
	}
	for _, c := range cases {
		if status, cause := Status(c.services); status != c.status || cause != c.cause {
			t.Errorf("%v: %s %q", c.services, status, cause)
		}
	}
}

func TestARefusedTokenEndsStartAndAnUnreachableChannelIsRetried(t *testing.T) {
	fake := &symphony{manifest: oneProject, enrolled: 1}
	a, _ := setup(t, fake, &docker{})
	if err := a.Start(context.Background()); err == nil || !strings.Contains(err.Error(), "enrolment_token_used") {
		t.Fatalf("err = %v", err)
	}

	b, logs := setup(t, &symphony{}, &docker{})
	_ = os.WriteFile(filepath.Join(b.ConfigDir, "url"), []byte("http://127.0.0.1:1/agent"), 0o644)
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	if err := b.Start(ctx); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("err = %v", err)
	}
	if !strings.Contains(logs.String(), "enrolment:") {
		t.Fatalf("logs = %q", logs.String())
	}

	c, _ := setup(t, &symphony{}, &docker{})
	_ = os.Remove(filepath.Join(c.ConfigDir, "enrolment-token"))
	if err := c.Start(context.Background()); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("no token: err = %v", err)
	}
	_ = os.Remove(filepath.Join(c.ConfigDir, "url"))
	if err := c.Start(context.Background()); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("no url: err = %v", err)
	}
}

func TestRunPassesUntilItsContextEnds(t *testing.T) {
	fake := &symphony{manifest: oneProject}
	a, _ := setup(t, fake, &docker{ps: `{"Service":"redis","State":"running","Health":"healthy"}`})
	runUntilReported(t, a, fake, 3)
}

// runUntilReported runs a until fake has count reports, then ends it by its context.
func runUntilReported(t *testing.T, a *Agent, fake *symphony, count int) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	ended := make(chan error, 1)
	go func() { ended <- a.Run(ctx) }()
	for reports := 0; reports < count && ctx.Err() == nil; time.Sleep(time.Millisecond) {
		fake.mu.Lock()
		reports = len(fake.reports)
		fake.mu.Unlock()
	}
	cancel()
	if err := <-ended; err != nil {
		t.Fatal(err)
	}
	fake.mu.Lock()
	defer fake.mu.Unlock()
	if len(fake.reports) < count {
		t.Fatalf("reports = %d", len(fake.reports))
	}
}

// What waits for a service goes on once it is up: the pass after one that read it starting does not wait an Interval.
func TestAHostWithAServiceStartingIsPassedOverAgainSoon(t *testing.T) {
	fake := &symphony{manifest: oneProject}
	starting := &docker{ps: `{"Service":"redis","State":"running","Health":"starting"}`}
	healthy := &docker{ps: `{"Service":"redis","State":"running","Health":"healthy"}`}
	a, _ := setup(t, fake, starting)
	a.Interval = time.Hour
	read := false
	a.Docker = func(ctx context.Context, dir string, args ...string) ([]byte, error) {
		if read {
			return healthy.run(ctx, dir, args...)
		}
		read = slices.Contains(args, "ps") && slices.Contains(args, "--format")
		return starting.run(ctx, dir, args...)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- a.Run(ctx) }()
	defer func() { cancel(); <-done }()

	for deadline := time.Now().Add(10 * time.Second); ; time.Sleep(5 * time.Millisecond) {
		fake.mu.Lock()
		statuses := make([]string, 0, len(fake.reports))
		for _, report := range fake.reports {
			statuses = append(statuses, report.Status)
		}
		fake.mu.Unlock()
		if slices.Contains(statuses, manifest.StatusLive) {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("reports %v", statuses)
		}
	}
}

func TestRunKeepsReportingWhileAnApplyWaits(t *testing.T) {
	fake := &symphony{manifest: oneProject}
	a, _ := setup(t, fake, &docker{hold: make(chan struct{})})
	// The pass reported applying once and never ended; the heartbeat kept the host heard.
	runUntilReported(t, a, fake, 3)
	fake.mu.Lock()
	defer fake.mu.Unlock()
	for _, report := range fake.reports {
		if report.Status != "applying" || report.HostManifestID != "hmf_1" {
			t.Fatalf("report = %+v", report)
		}
	}
}

func TestTheHeartbeatSaysWhatTheHostIsDoingWhenThePassIsQuiet(t *testing.T) {
	fake := &symphony{manifest: oneProject}
	d := &docker{ps: `{"Service":"redis","State":"running","Health":"healthy"}`, hold: make(chan struct{})}
	a, _ := setup(t, fake, d)
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	reports := func() []manifest.Report {
		fake.mu.Lock()
		defer fake.mu.Unlock()
		return append([]manifest.Report(nil), fake.reports...)
	}
	later := func() time.Time { return time.Now().Add(time.Hour) }

	// Before any pass reported, the host is reported applying, with no manifest.
	a.Heartbeat(context.Background(), later())
	if got := reports(); len(got) != 1 || got[0].Status != "applying" || got[0].HostManifestID != "" {
		t.Fatalf("reports = %+v", got)
	}

	passed := make(chan struct{})
	go func() {
		a.Pass(context.Background())
		close(passed)
	}()
	for len(reports()) < 2 {
		time.Sleep(time.Millisecond)
	}
	// Reported within the interval: nothing more.
	a.Heartbeat(context.Background(), time.Now())
	if got := reports(); len(got) != 2 {
		t.Fatalf("reports = %+v", got)
	}
	// The apply waits: the heartbeat reports the host applying its manifest.
	a.Heartbeat(context.Background(), later())
	if got := reports(); len(got) != 3 || got[2].Status != "applying" || got[2].HostManifestID != "hmf_1" {
		t.Fatalf("reports = %+v", got)
	}

	close(d.hold)
	<-passed
	// After the pass, the heartbeat repeats what it reported.
	a.Heartbeat(context.Background(), later())
	if got := reports(); len(got) != 5 || got[4].Status != "live" || got[4].Services["cycle-dev/redis"] != "healthy" {
		t.Fatalf("reports = %+v", got)
	}
}

// A pass and the heartbeat report from loops of their own: the report that says how the host is now is the last
// Symphony gets, however long the one before it is on its way.
func TestAnOlderReportNeverReachesSymphonyAfterANewerOne(t *testing.T) {
	fake := &symphony{manifest: oneProject, holdReport: make(chan struct{})}
	a, _ := setup(t, fake, &docker{})
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	var sent sync.WaitGroup
	sent.Add(2)
	go func() {
		defer sent.Done()
		a.Heartbeat(context.Background(), time.Now().Add(time.Hour))
	}()
	for fake.reported.Load() == 0 {
		time.Sleep(time.Millisecond)
	}
	go func() {
		defer sent.Done()
		a.report(context.Background(), manifest.Report{Status: manifest.StatusLive, HostManifestID: "hmf_1"})
	}()
	// The time a second report takes to come, were it not to wait for the first.
	for deadline := time.Now().Add(200 * time.Millisecond); fake.reported.Load() < 2 && time.Now().Before(deadline); time.Sleep(time.Millisecond) {
	}
	time.Sleep(20 * time.Millisecond)
	close(fake.holdReport)
	sent.Wait()
	if got := fake.reports; len(got) != 2 || got[0].Status != manifest.StatusApplying || got[1].Status != manifest.StatusLive {
		t.Fatalf("reports = %+v", got)
	}
}

func TestThePinnedClaudeCodeIsFetchedAheadAndReportedReadyAtOnce(t *testing.T) {
	fake := &symphony{manifest: oneProject, claudeCode: `{"version":"2.1.337","platform":"linux-amd64","sha256":"` + strings.Repeat("0", 64) + `"}`}
	a, _ := setup(t, fake, &docker{ps: `{"Service":"redis","State":"running","Health":"healthy"}`})
	a.Sandboxes = &sandboxes{}
	a.Runners = cachedRunner(t)
	a.Interval = time.Hour
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		_ = a.Run(ctx)
		close(done)
	}()
	deadline := time.Now().Add(5 * time.Second)
	for {
		fake.mu.Lock()
		var last manifest.Report
		if len(fake.reports) > 0 {
			last = fake.reports[len(fake.reports)-1]
		}
		fake.mu.Unlock()
		if last.Capacity != nil && last.Capacity.ClaudeCode != nil && *last.Capacity.ClaudeCode == (manifest.ClaudeCodeStatus{Version: "2.1.337", State: "ready"}) {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("no report of the ready Claude Code: %+v", last.Capacity)
		}
		time.Sleep(5 * time.Millisecond)
	}
	cancel()
	<-done
}

func TestAManifestTheChannelRefusesIsLoggedAndNothingRuns(t *testing.T) {
	fake := &symphony{manifest: "{not json"}
	a, logs := setup(t, fake, &docker{})
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	a.Pass(context.Background())
	if len(fake.reports) != 0 || !strings.Contains(logs.String(), "manifest:") {
		t.Fatalf("reports %v logs %q", fake.reports, logs.String())
	}
}

var twoCommands = "id: 41\ndata: {\"id\":41,\"type\":\"run.start\",\"run_id\":\"run-1\",\"run_token\":\"rt\",\"spec\":" + runSpec +
	",\"runner\":{\"tree\":\"" + runnerTree + "\",\"platform\":\"" + testPlatform + "\",\"sha256\":\"" + strings.Repeat("0", 64) + "\"}" +
	",\"claude_code\":{\"version\":\"2.1.337\",\"platform\":\"" + testPlatform + "\",\"sha256\":\"" + strings.Repeat("0", 64) + "\"}}\n\n" +
	"id: 42\ndata: {\"id\":42,\"type\":\"answer\",\"run_id\":\"run-1\",\"question_id\":\"q-1\",\"answer\":{\"text\":\"yes\"}}\n\n"

func TestRunHandsTheCommandStreamToTheSandboxesBesideTheManifestLoopAndReportsCapacity(t *testing.T) {
	fake := &symphony{manifest: oneProject, commands: twoCommands}
	a, logs := setup(t, fake, &docker{ps: `{"Service":"redis","State":"running","Health":"healthy"}`})
	d := &sandboxes{}
	a.Sandboxes = d
	a.Runners = cachedRunner(t)
	a.MaxSlots = 4
	a.HostKind = "linux"
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- a.Run(ctx) }()

	deadline := time.Now().Add(2 * time.Second)
	for {
		fake.mu.Lock()
		acked := len(fake.acks)
		var last manifest.Report
		if len(fake.reports) > 0 {
			last = fake.reports[len(fake.reports)-1]
		}
		fake.mu.Unlock()
		if acked == 2 && last.Capacity != nil && last.Capacity.SlotsUsed == 1 && last.Capacity.PlacesByRuns {
			// 4 CPUs and 8 GB: two slots, one held by the ticket.
			if last.Capacity.SlotsTotal != 2 || last.Capacity.HostKind != "linux" || last.Capacity.Platform != testPlatform || !reflect.DeepEqual(last.Capacity.RunImages, []string{"run:abc"}) {
				t.Fatalf("capacity %+v", last.Capacity)
			}
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("acks %d, last report %+v, logs %q", acked, last, logs.String())
		}
		time.Sleep(5 * time.Millisecond)
	}
	cancel()
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	want := []string{"create formbricks-SY-1", "start formbricks-SY-1", "health formbricks-SY-1", "deliver formbricks-SY-1"}
	if strings.Join(d.calls, ",") != strings.Join(want, ",") {
		t.Fatalf("calls %v", d.calls)
	}
	if d.started[0].Env["CLAUDE_CODE_OAUTH_TOKEN"] != "pw" || d.started[0].Env["SYMPHONY_RUN_TOKEN"] != "rt" {
		t.Fatalf("env names %d", len(d.started[0].Env))
	}
	fake.mu.Lock()
	defer fake.mu.Unlock()
	// The run's secrets are asked for the run; the manifest loop's beside them are the environments'.
	var runSecrets []string
	for _, name := range fake.secrets {
		if strings.HasPrefix(name, "run-1 ") {
			runSecrets = append(runSecrets, name)
		}
	}
	if strings.Join(runSecrets, ",") != "run-1 CLAUDE_CODE_OAUTH_TOKEN,run-1 DATABASE_URL" {
		t.Fatalf("secrets %v", fake.secrets)
	}
}

// Every agent that starts has a restore to wait for, whatever its driver: a run command waits from the moment the agent
// has its runs, so nothing Run or RunMachine does before the restore can let one through.
func TestAStartedAgentCarriesOutNoRunCommandUntilItsRestoreIsOver(t *testing.T) {
	for name, driver := range map[string]func(*sandboxes) sandbox.Driver{
		"made again": func(made *sandboxes) sandbox.Driver { return made },
		"taken on":   func(made *sandboxes) sandbox.Driver { return &ticketVMs{sandboxes: made} },
	} {
		t.Run(name, func(t *testing.T) {
			a, _ := setup(t, &symphony{manifest: oneProject}, &docker{})
			made := &sandboxes{}
			runs, _, _, _ := newRuns(t, t.TempDir())
			a.Sandboxes, a.Runners = driver(made), runs.Runners
			if err := a.Start(context.Background()); err != nil {
				t.Fatal(err)
			}
			a.runs.DownloadRunner, a.runs.DownloadClaudeCode, a.runs.Secret = runs.DownloadRunner, runs.DownloadClaudeCode, runs.Secret
			ended, end := context.WithCancel(context.Background())
			end()
			if err := a.handleHostCommand(ended, start(t, "run-1", runSpec)); !errors.Is(err, context.Canceled) || len(made.calls) != 0 || len(a.runs.SandboxKeys()) != 0 {
				t.Fatalf("err %v, calls %v", err, made.calls)
			}
			a.runs.Restore(context.Background())
			if err := a.handleHostCommand(context.Background(), start(t, "run-1", runSpec)); err != nil || made.count("create ") != 1 {
				t.Fatalf("err %v, calls %v", err, made.calls)
			}
		})
	}
}

// cachedRunner is a runner cache that holds the release of runnerTree already: no download.
func cachedRunner(t *testing.T) *runnerrelease.Cache {
	t.Helper()
	cache := &runnerrelease.Cache{Root: filepath.Join(t.TempDir(), "runners")}
	executable := filepath.Join(cache.Folder(runnerTree), runnerrelease.Executable)
	if err := os.MkdirAll(filepath.Dir(executable), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(executable, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	// The digest twoCommands' run.start carries.
	if err := os.WriteFile(filepath.Join(cache.Folder(runnerTree), ".sha256"), []byte(strings.Repeat("0", 64)+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	claude := filepath.Join(cache.Folder(runnerrelease.ClaudeCodeFolder("2.1.337")), runnerrelease.ClaudeCodeExecutable)
	if err := os.MkdirAll(filepath.Dir(claude), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(claude, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(cache.Folder(runnerrelease.ClaudeCodeFolder("2.1.337")), ".sha256"), []byte(strings.Repeat("0", 64)+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	return cache
}

type writerFunc func([]byte) (int, error)

func (write writerFunc) Write(line []byte) (int, error) { return write(line) }

func TestWithoutSandboxesEveryCommandIsRefusedAndNotAcked(t *testing.T) {
	fake := &symphony{manifest: oneProject, commands: twoCommands}
	a, logs := setup(t, fake, &docker{ps: `{"Service":"redis","State":"running","Health":"healthy"}`})
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	// Refused a second time, the first command was kept and not acked in between.
	refusals := 0
	a.Log.SetOutput(writerFunc(func(line []byte) (int, error) {
		if strings.Contains(string(line), "command 41 (run.start, run run-1) refused") {
			refusals++
		}
		if refusals == 2 {
			cancel()
		}
		return logs.Write(line)
	}))
	if err := a.Run(ctx); err != nil {
		t.Fatal(err)
	}
	fake.mu.Lock()
	defer fake.mu.Unlock()
	if len(fake.acks) != 0 || refusals != 2 || !strings.Contains(logs.String(), "refused: this host has no sandbox driver") {
		t.Fatalf("acks %v logs %q", fake.acks, logs.String())
	}
}

// A macOS host runs no environments: it applies nothing, and says so when it is given one.
func TestWithEnvironmentsOffNothingIsAppliedAndAnEnvironmentIsAFailure(t *testing.T) {
	fake := &symphony{manifest: oneProject}
	d := &docker{ps: `{"Service":"redis","State":"running","Health":"healthy"}`}
	a, _ := setup(t, fake, d)
	a.EnvironmentsOff = true
	a.Sandboxes = &sandboxes{}
	a.MaxSlots = 4
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	a.Pass(context.Background())
	fake.manifest = `{"id":"hmf_2","projects":[]}`
	a.Pass(context.Background())

	if len(fake.reports) != 2 || len(fake.secrets) != 0 {
		t.Fatalf("reports %+v secrets %v", fake.reports, fake.secrets)
	}
	failed, live := fake.reports[0], fake.reports[1]
	if failed.Status != "failed" || failed.Error != "environments are off on this host (cycle-dev)" || len(failed.Services) != 0 {
		t.Fatalf("with an environment: %+v", failed)
	}
	if live.Status != "live" || live.HostManifestID != "hmf_2" || live.Capacity == nil || live.Capacity.SlotsTotal != 2 {
		t.Fatalf("without: %+v", live)
	}
}

// The limits Symphony answers a report with are the host's from then on, whatever its CPUs and memory.
func TestAHostTakesWhatSymphonysLimitsSay(t *testing.T) {
	fake := &symphony{manifest: `{"id":"hmf_1","projects":[]}`, vmLimits: `{"places":5,"tickets":4,"github_jobs":2,"kept_for_github":1}`}
	a, _ := setup(t, fake, &docker{})
	a.EnvironmentsOff = true
	a.Sandboxes = &sandboxes{}
	a.MaxSlots = 4
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	a.Pass(context.Background())
	a.Pass(context.Background())
	before, after := fake.reports[0].Capacity, fake.reports[1].Capacity
	if before.SlotsTotal != 2 || after.SlotsTotal != 4 || after.Sandboxes == nil || len(after.Sandboxes) != 0 {
		t.Fatalf("capacity %+v, then %+v", before, after)
	}

	// A Symphony that sets none, as one that went back a version: what the host counts itself.
	fake.mu.Lock()
	fake.vmLimits = ""
	fake.mu.Unlock()
	a.Pass(context.Background())
	a.Pass(context.Background())
	if last := fake.reports[len(fake.reports)-1].Capacity; last.SlotsTotal != 2 {
		t.Fatalf("capacity %+v", last)
	}
}

// A host without a sandbox driver takes no run: it reports no slots.
func TestAHostWithoutASandboxDriverReportsNoSlots(t *testing.T) {
	fake := &symphony{manifest: `{"id":"hmf_1","projects":[]}`}
	a, _ := setup(t, fake, &docker{})
	a.MaxSlots = 4
	a.HostKind = "macos"
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	a.Pass(context.Background())
	last := fake.reports[len(fake.reports)-1]
	if last.Capacity == nil || last.Capacity.SlotsTotal != 0 || last.Capacity.SlotsUsed != 0 || last.Capacity.HostKind != "macos" {
		t.Fatalf("capacity %+v", last.Capacity)
	}
}

// offeringSandboxes are sandboxes that offer a run more than their kind.
type offeringSandboxes struct {
	*sandboxes
	passesReported *int
}

func (offeringSandboxes) Capabilities() map[string]string { return map[string]string{"node": "24"} }

func (offeringSandboxes) OperatorAccess() manifest.OperatorAccess {
	return manifest.OperatorAccess{Provisioned: true, AuthorizedKey: "ssh-ed25519 AAAAkey", HostKey: "ssh-ed25519 AAAAhost"}
}

func (s offeringSandboxes) UnclosedPasses() []manifest.UnclosedPass {
	return []manifest.UnclosedPass{{PassID: "run-1", State: manifest.PassStillRunning, Detail: "QA (pid 7) still running"}}
}

func (s offeringSandboxes) UnclosedPassesReported() {
	if s.passesReported != nil {
		*s.passesReported++
	}
}

func (offeringSandboxes) DesktopTurns() *manifest.Desktop {
	return &manifest.Desktop{Holder: &manifest.DesktopTurn{Kind: manifest.DesktopTurnQA, Sandbox: "greet-SY-1"}, Waiting: []manifest.DesktopTurn{}}
}

// A host reports what its sandboxes offer, which places the runs that require it.
func TestAHostReportsWhatItsSandboxesOffer(t *testing.T) {
	fake := &symphony{manifest: `{"id":"hmf_1","projects":[]}`}
	a, _ := setup(t, fake, &docker{})
	a.HostKind = "linux"
	passesReported := 0
	a.Sandboxes = offeringSandboxes{&sandboxes{}, &passesReported}
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	a.Pass(context.Background())
	last := fake.reports[len(fake.reports)-1]
	if last.Capacity == nil || last.Capacity.Capabilities["node"] != "24" {
		t.Fatalf("capacity %+v", last.Capacity)
	}
	// And the passes whose apps it does not know to be closed, told once a report took them.
	if len(last.UnclosedPasses) != 1 || last.UnclosedPasses[0].PassID != "run-1" || passesReported != len(fake.reports) {
		t.Fatalf("unclosed %+v, %d taken of %d", last.UnclosedPasses, passesReported, len(fake.reports))
	}
	// And whose turn it is on its desktop.
	if last.Desktop == nil || last.Desktop.Holder == nil || last.Desktop.Holder.Sandbox != "greet-SY-1" {
		t.Fatalf("desktop %+v", last.Desktop)
	}
	// And how a person's SSH session reaches it.
	if last.OperatorAccess == nil || !last.OperatorAccess.Provisioned || last.OperatorAccess.HostKey != "ssh-ed25519 AAAAhost" {
		t.Fatalf("operator access %+v", last.OperatorAccess)
	}
}

func TestTheHostReportsWhileItsSandboxesAreSetUpAgain(t *testing.T) {
	fake := &symphony{manifest: oneProject}
	a, _ := setup(t, fake, &docker{ps: `{"Service":"redis","State":"running","Health":"healthy"}`})
	d := &sandboxes{creating: make(chan string), release: make(chan struct{})}
	a.Sandboxes = d
	a.Runners = cachedRunner(t)
	held := filepath.Join(a.StateDir, "runs")
	for dir, content := range map[string]string{"tickets": "run-1", "specs": runSpec} {
		if err := os.MkdirAll(filepath.Join(held, dir), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(held, dir, "formbricks-SY-1"), []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- a.Run(ctx) }()

	// The sandbox's Create hangs (a slow docker): the heartbeat reports the host meanwhile.
	<-d.creating
	deadline := time.Now().Add(2 * time.Second)
	for {
		fake.mu.Lock()
		reported := len(fake.reports)
		fake.mu.Unlock()
		if reported > 0 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the host was silent while its sandboxes were set up again")
		}
		time.Sleep(5 * time.Millisecond)
	}
	close(d.release)
	cancel()
	if err := <-done; err != nil {
		t.Fatal(err)
	}
}
