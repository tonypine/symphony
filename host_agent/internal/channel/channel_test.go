package channel

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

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
			if r.Method != http.MethodPost || r.Header.Get("Authorization") != "Bearer agc_1.secret" {
				t.Errorf("request = %s %q", r.Method, r.Header.Get("Authorization"))
			}
			_, _ = w.Write([]byte(`{"host_id":"hst_vm","user_data":"#cloud-config\n"}`))
		case "/agent/report":
			_, _ = w.Write([]byte(`{"host_id":"hst_m","reported_at":"now","host_vm":{"host_id":"hst_vm","name":"symphony-host","status":"Restarting host","last_reported_at":null,"slots_used":2}}`))
		}
	})
	ctx := context.Background()
	if enrolment, err := client.Enrol(ctx, "sec_t.x", "tony-pc", "0.3.0", "machine"); err != nil || enrolment.HostID != "hst_m" {
		t.Fatalf("enrolment = %+v, %v", enrolment, err)
	}
	vm, err := client.HostVMEnrolment(ctx)
	if err != nil || vm != (HostVMEnrolment{HostID: "hst_vm", UserData: "#cloud-config\n"}) {
		t.Fatalf("host VM enrolment = %+v, %v", vm, err)
	}
	answer, err := client.Report(ctx, manifest.Report{Status: manifest.StatusLive, HostVM: &manifest.HostVM{State: "Running"}})
	want := HostVMSummary{HostID: "hst_vm", Name: "symphony-host", Status: "Restarting host", SlotsUsed: 2}
	if err != nil || answer.HostVM == nil || *answer.HostVM != want {
		t.Fatalf("answer = %+v, %v", answer, err)
	}
}
