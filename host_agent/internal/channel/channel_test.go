package channel

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

func server(t *testing.T, handler http.HandlerFunc) *Client {
	t.Helper()
	s := httptest.NewServer(handler)
	t.Cleanup(s.Close)
	return New(s.URL+"/agent/", "agc_1.secret")
}

func TestEnrolSendsTheTokenWithoutACredential(t *testing.T) {
	client := server(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.URL.Path != "/agent/enrol" || r.Header.Get("Authorization") != "" {
			t.Errorf("request = %s %s %q", r.Method, r.URL.Path, r.Header.Get("Authorization"))
		}
		var body map[string]string
		_ = json.NewDecoder(r.Body).Decode(&body)
		if body["token"] != "sec_t.x" || body["name"] != "vm" || body["agent_version"] != "0.1.0" || body["kind"] != "" {
			t.Errorf("body = %v", body)
		}
		_, _ = w.Write([]byte(`{"host_id":"hst_1","agent_credential":"agc_1.secret"}`))
	})
	enrolment, err := client.Enrol(context.Background(), "sec_t.x", "vm", "0.1.0", "")
	if err != nil || enrolment != (Enrolment{HostID: "hst_1", Credential: "agc_1.secret"}) {
		t.Fatalf("enrolment = %+v, %v", enrolment, err)
	}
}

func TestTheManifestSecretsAndReportCarryTheCredential(t *testing.T) {
	var reported manifest.Report
	client := server(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer agc_1.secret" {
			t.Errorf("authorization = %q", r.Header.Get("Authorization"))
		}
		switch r.URL.Path {
		case "/agent/manifest":
			_, _ = w.Write([]byte(`{"id":"hmf_1","projects":[{"name":"p","services":["redis"],"files":{"compose.yml":"{}"},"secrets":[]}]}`))
		case "/agent/secrets":
			if r.URL.Query().Get("name") != "cycle/dev/REDIS_PASSWORD" {
				t.Errorf("name = %q", r.URL.Query().Get("name"))
			}
			_, _ = w.Write([]byte(`{"name":"cycle/dev/REDIS_PASSWORD","value":"pw"}`))
		case "/agent/report":
			_ = json.NewDecoder(r.Body).Decode(&reported)
			_, _ = w.Write([]byte(`{"host_id":"hst_1","reported_at":"now"}`))
		}
	})
	ctx := context.Background()
	m, err := client.Manifest(ctx)
	if err != nil || m.ID != "hmf_1" || m.Projects[0].Files["compose.yml"] != "{}" {
		t.Fatalf("manifest = %+v, %v", m, err)
	}
	value, err := client.Secret(ctx, "cycle/dev/REDIS_PASSWORD")
	if err != nil || value != "pw" {
		t.Fatalf("secret = %q, %v", value, err)
	}
	if answer, err := client.Report(ctx, manifest.Report{Status: manifest.StatusLive, HostManifestID: "hmf_1"}); err != nil || answer.HostVM != nil {
		t.Fatal(answer, err)
	}
	if reported.Status != "live" || reported.HostManifestID != "hmf_1" {
		t.Fatalf("reported = %+v", reported)
	}
}

func TestARefusalNamesItsCodeAndA401IsUnauthorized(t *testing.T) {
	client := server(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/agent/manifest" {
			w.WriteHeader(http.StatusUnauthorized)
			_, _ = w.Write([]byte(`{"error":{"code":"unauthorized","message":"Invalid or missing agent credential"}}`))
			return
		}
		w.WriteHeader(http.StatusNotFound)
		_, _ = w.Write([]byte("plain"))
	})
	_, err := client.Manifest(context.Background())
	if !errors.Is(err, ErrUnauthorized) || !strings.Contains(err.Error(), "unauthorized: Invalid") {
		t.Fatalf("err = %v", err)
	}
	_, err = client.Secret(context.Background(), "x")
	if err == nil || errors.Is(err, ErrUnauthorized) || !strings.Contains(err.Error(), "GET /secrets: 404 plain") {
		t.Fatalf("err = %v", err)
	}
}

func TestAMachineEnrolsAsOneAndAsksForItsHostVM(t *testing.T) {
	client := server(t, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/agent/enrol":
			var body map[string]string
			_ = json.NewDecoder(r.Body).Decode(&body)
			if body["kind"] != "machine" {
				t.Errorf("body = %v", body)
			}
			_, _ = w.Write([]byte(`{"host_id":"hst_m","agent_credential":"agc_1.secret"}`))
		case "/agent/host_vm/enrolment":
			var body map[string]string
			_ = json.NewDecoder(r.Body).Decode(&body)
			if r.Method != http.MethodPost || r.Header.Get("Authorization") != "Bearer agc_1.secret" || body["platform"] != "macos" || body["making"] != "recreate" || body["step_id"] != "vms_1" {
				t.Errorf("request = %s %q %v", r.Method, r.Header.Get("Authorization"), body)
			}
			_, _ = w.Write([]byte(`{"host_id":"hst_vm","user_data":"#cloud-config\n","allowed":true}`))
		case "/agent/report":
			_, _ = w.Write([]byte(`{"host_id":"hst_m","reported_at":"now","host_vm":{"host_id":"hst_vm","name":"symphony-host","status":"Restarting host","last_reported_at":null,"slots_used":2}}`))
		}
	})
	ctx := context.Background()
	if enrolment, err := client.Enrol(ctx, "sec_t.x", "tony-pc", "0.3.0", "machine"); err != nil || enrolment.HostID != "hst_m" {
		t.Fatalf("enrolment = %+v, %v", enrolment, err)
	}
	vm, err := client.HostVMEnrolment(ctx, "macos", Making{What: MakingAgain, StepID: "vms_1"})
	if err != nil || vm != (HostVMEnrolment{HostID: "hst_vm", UserData: "#cloud-config\n", Allowed: true}) {
		t.Fatalf("host VM enrolment = %+v, %v", vm, err)
	}
	answer, err := client.Report(ctx, manifest.Report{Status: manifest.StatusLive, HostVM: &manifest.HostVM{State: "Running"}})
	want := HostVMSummary{HostID: "hst_vm", Name: "symphony-host", Status: "Restarting host", SlotsUsed: 2}
	if err != nil || answer.HostVM == nil || *answer.HostVM != want {
		t.Fatalf("answer = %+v, %v", answer, err)
	}
}

func TestPairSendsTheCodeInTheBodyWithoutACredential(t *testing.T) {
	client := server(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.URL.Path != "/agent/pairing" || r.URL.RawQuery != "" || r.Header.Get("Authorization") != "" {
			t.Errorf("request = %s %s?%s %q", r.Method, r.URL.Path, r.URL.RawQuery, r.Header.Get("Authorization"))
		}
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		if body["code"] != "ABCD-EFGH" || body["name"] != "tony-pc" || body["cpu_cores"] != float64(16) || body["disk_free_gb"] != float64(400) {
			t.Errorf("body = %v", body)
		}
		_, _ = w.Write([]byte(`{"host_id":"hst_1","agent_credential":"agc_1.secret","vm_settings":{"current":null,"wanted":null,"failed":null,` +
			`"limits":{"cpu_cores":{"min":1,"max":14}},"suggested":{"cpu_cores":8,"memory_gb":16,"disk_gb":100}}}`))
	})
	client.Credential = ""
	facts := MachineFacts{Name: "tony-pc", AgentVersion: "0.4.0", CPUCores: 16, MemoryGB: 32, DiskFreeGB: 400}
	pairing, err := client.Pair(context.Background(), "ABCD-EFGH", facts)
	if err != nil || pairing.HostID != "hst_1" || pairing.Credential != "agc_1.secret" {
		t.Fatalf("pairing = %+v, %v", pairing, err)
	}
	if pairing.VMSettings.Current != nil || pairing.VMSettings.Suggested != (Settings{CPUCores: 8, MemoryGB: 16, DiskGB: 100}) || pairing.VMSettings.Limits["cpu_cores"] != (Limit{Min: 1, Max: 14}) {
		t.Fatalf("settings = %+v", pairing.VMSettings)
	}
}

func TestAWrongCodeIsARefusalWithSymphonysMessage(t *testing.T) {
	client := server(t, func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = w.Write([]byte(`{"error":{"code":"unknown","message":"Symphony knows no such code."}}`))
	})
	_, err := client.Pair(context.Background(), "AAAA-AAAA", MachineFacts{Name: "pc"})
	var refused *RefusedError
	if !errors.As(err, &refused) || refused.Message != "Symphony knows no such code." || !errors.Is(err, ErrUnauthorized) {
		t.Fatalf("err = %v", err)
	}
	if err.Error() != "symphony refused the agent's credential: unknown: Symphony knows no such code." {
		t.Fatalf("err = %q", err.Error())
	}
}

func TestChangeVMSettingsPutsThemWithTheCredential(t *testing.T) {
	client := server(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPut || r.URL.Path != "/agent/vm_settings" || r.Header.Get("Authorization") != "Bearer agc_1.secret" {
			t.Errorf("request = %s %s", r.Method, r.URL.Path)
		}
		var body struct {
			HostID string `json:"host_id"`
			Settings
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		if body.HostID != "hst_vm" || body.Settings != (Settings{CPUCores: 4, MemoryGB: 8, DiskGB: 100}) {
			t.Errorf("body = %+v", body)
		}
		_, _ = w.Write([]byte(`{"vm_settings":{"current":{"cpu_cores":4,"memory_gb":8,"disk_gb":100}}}`))
	})
	view, err := client.ChangeVMSettings(context.Background(), "hst_vm", Settings{CPUCores: 4, MemoryGB: 8, DiskGB: 100})
	if err != nil || view.Current == nil || *view.Current != (Settings{CPUCores: 4, MemoryGB: 8, DiskGB: 100}) {
		t.Fatalf("view = %+v, %v", view, err)
	}
}

func TestARefusedPullCredentialIsPostedWithTheRunAndWhenItWasSet(t *testing.T) {
	client := server(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.URL.Path != "/agent/image_pull_credential/refused" || r.Header.Get("Authorization") != "Bearer agc_1.secret" {
			t.Errorf("request = %s %s", r.Method, r.URL.Path)
		}
		var body map[string]string
		_ = json.NewDecoder(r.Body).Decode(&body)
		if body["run_id"] != "run-1" || body["set_at"] != "2026-12-08T09:00:00Z" || len(body) != 2 {
			t.Errorf("body = %v", body)
		}
		_, _ = w.Write([]byte(`{"refused":true}`))
	})
	if err := client.RefuseImagePullCredential(context.Background(), "run-1", "2026-12-08T09:00:00Z"); err != nil {
		t.Fatal(err)
	}
}

func TestRunnerStreamsTheTarballWithTheCredentialAndARefusalNamesItsCode(t *testing.T) {
	tree := strings.Repeat("e", 40)
	client := server(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer agc_1.secret" {
			t.Errorf("authorization = %q", r.Header.Get("Authorization"))
		}
		switch r.URL.Path {
		case "/agent/runner/" + tree + "/linux-amd64":
			_, _ = w.Write([]byte("tarball"))
		default:
			w.WriteHeader(http.StatusNotFound)
			_, _ = w.Write([]byte(`{"error":{"code":"not_built","message":"Not built."}}`))
		}
	})
	var into strings.Builder
	if err := client.Runner(context.Background(), tree, "linux-amd64", &into); err != nil || into.String() != "tarball" {
		t.Fatalf("runner = %q, %v", into.String(), err)
	}
	err := client.Runner(context.Background(), tree, "linux-arm64", &into)
	var refused *RefusedError
	if !errors.As(err, &refused) || refused.Code != "not_built" || refused.Status != http.StatusNotFound {
		t.Fatalf("err = %v", err)
	}
}

func TestRunnerCancelsADownloadThatStopsSending(t *testing.T) {
	tree := strings.Repeat("e", 40)
	release := make(chan struct{})
	t.Cleanup(func() { close(release) })
	client := server(t, func(w http.ResponseWriter, r *http.Request) {
		// A slow stream that keeps moving is not cut short, then nothing comes.
		for i := 0; i < 3; i++ {
			_, _ = w.Write([]byte("part"))
			w.(http.Flusher).Flush()
			time.Sleep(30 * time.Millisecond)
		}
		select {
		case <-release:
		case <-r.Context().Done():
		}
	})
	client.RunnerStall = 80 * time.Millisecond
	var into strings.Builder
	started := time.Now()
	err := client.Runner(context.Background(), tree, "linux-amd64", &into)
	if err == nil || !strings.Contains(err.Error(), "sent nothing for 80ms") || into.String() != "partpartpart" {
		t.Fatalf("runner = %q, %v", into.String(), err)
	}
	if elapsed := time.Since(started); elapsed > 5*time.Second {
		t.Fatalf("took %s", elapsed)
	}
}

func TestRunnerCancelsAServerThatNeverAnswers(t *testing.T) {
	release := make(chan struct{})
	t.Cleanup(func() { close(release) })
	client := server(t, func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-release:
		case <-r.Context().Done():
		}
	})
	client.RunnerStall = 50 * time.Millisecond
	err := client.Runner(context.Background(), strings.Repeat("e", 40), "linux-amd64", io.Discard)
	if err == nil || !strings.Contains(err.Error(), "sent nothing") {
		t.Fatalf("err = %v", err)
	}
}

func TestRunnerReportsItsOwnCancelAsItIs(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	client := server(t, func(w http.ResponseWriter, r *http.Request) { cancel(); <-r.Context().Done() })
	err := client.Runner(ctx, strings.Repeat("e", 40), "linux-amd64", io.Discard)
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("err = %v", err)
	}
}

func TestAgentBinaryStreamsTheAgentForTheArchitecture(t *testing.T) {
	client := server(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/agent/binary/windows-amd64" {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		_, _ = w.Write([]byte("MZ-agent"))
	})
	var into strings.Builder
	if err := client.AgentBinary(context.Background(), "windows-amd64", &into); err != nil || into.String() != "MZ-agent" {
		t.Fatalf("agent = %q, %v", into.String(), err)
	}
}

func TestADeploysPullCredentialIsAskedForAndRefusedByTheDeploy(t *testing.T) {
	var asked []string
	client := server(t, func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		asked = append(asked, r.Method+" "+r.URL.String()+" "+strings.TrimSpace(string(body)))
		_, _ = w.Write([]byte(`{"username":"puller","token":"fake-token","set_at":"2026-12-08T09:00:00Z"}`))
	})
	credential, err := client.DeployPullCredential(context.Background(), "dep_1")
	if err != nil || credential.Username != "puller" || credential.Token != "fake-token" {
		t.Fatalf("user %q, %v", credential.Username, err)
	}
	if err := client.RefuseDeployPullCredential(context.Background(), "dep_1", credential.SetAt); err != nil {
		t.Fatal(err)
	}
	want := []string{
		"GET /agent/image_pull_credential?deploy_id=dep_1 ",
		`POST /agent/image_pull_credential/refused {"deploy_id":"dep_1","set_at":"2026-12-08T09:00:00Z"}`,
	}
	if strings.Join(asked, "\n") != strings.Join(want, "\n") {
		t.Fatalf("asked\n%s", strings.Join(asked, "\n"))
	}
}

func TestACopysPiecesAndItsEndAreAskedByNumber(t *testing.T) {
	var asked []string
	client := server(t, func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		asked = append(asked, r.Method+" "+r.URL.Path+" "+strings.TrimSpace(string(body)))
		switch r.URL.Path {
		case "/agent/data_copies/cpy_1/pieces/1":
			_, _ = w.Write([]byte(`{"piece":{"number":1,"service":"redis","data":"aGk=","end":false}}`))
		case "/agent/data_copies/cpy_1/pieces/2":
			_, _ = w.Write([]byte(`{"piece":null}`))
		default:
			_, _ = w.Write([]byte(`{"ok":true}`))
		}
	})
	ctx := context.Background()
	if err := client.SendCopyPiece(ctx, "cpy_1", CopyPiece{Number: 1, Service: "redis", Data: []byte("hi")}); err != nil {
		t.Fatal(err)
	}
	if piece, err := client.CopyPiece(ctx, "cpy_1", 1); err != nil || piece == nil || string(piece.Data) != "hi" {
		t.Fatalf("piece = %+v, %v", piece, err)
	}
	if piece, err := client.CopyPiece(ctx, "cpy_1", 2); err != nil || piece != nil {
		t.Fatalf("piece = %+v, %v", piece, err)
	}
	if err := client.EndCopy(ctx, "cpy_1", CopyResult{Services: map[string]CopiedService{"redis": {SHA256: "ab", Bytes: 2, Counts: map[string]int64{"db0": 1}}}}); err != nil {
		t.Fatal(err)
	}
	want := []string{
		`POST /agent/data_copies/cpy_1/pieces {"number":1,"service":"redis","data":"aGk="}`,
		"GET /agent/data_copies/cpy_1/pieces/1 ", "GET /agent/data_copies/cpy_1/pieces/2 ",
		`POST /agent/data_copies/cpy_1/end {"services":{"redis":{"sha256":"ab","bytes":2,"counts":{"db0":1}}}}`,
	}
	if strings.Join(asked, "\n") != strings.Join(want, "\n") {
		t.Fatalf("asked:\n%s", strings.Join(asked, "\n"))
	}
}
