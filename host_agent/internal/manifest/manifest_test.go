package manifest

import (
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

func contract(t *testing.T, name string) []byte {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("..", "..", "..", "test", "support", "fixtures", "host_agent", name))
	if err != nil {
		t.Fatal(err)
	}
	return data
}

func TestTheContractManifestDecodes(t *testing.T) {
	var m Manifest
	if err := json.Unmarshal(contract(t, "manifest.json"), &m); err != nil {
		t.Fatal(err)
	}
	if m.ID != "hmf_contract" || len(m.Projects) != 1 {
		t.Fatalf("manifest = %+v", m)
	}
	p := m.Projects[0]
	if p.Name != "mayor-profile-staging" || !reflect.DeepEqual(p.Services, []string{"postgres", "redis"}) {
		t.Fatalf("project = %+v", p)
	}
	if !strings.Contains(p.Files["compose.yml"], "postgres_password") {
		t.Fatalf("compose.yml = %q", p.Files["compose.yml"])
	}
	if !reflect.DeepEqual(m.Removals, []Removal{{ID: "env_contract", Projects: []string{"shop-preview", "shop-preview-abc"}}}) {
		t.Fatalf("removals = %+v", m.Removals)
	}
	want := []Secret{
		{Name: "mayor-profile/staging/POSTGRES_PASSWORD", File: "secrets/postgres_password"},
		{Name: "mayor-profile/staging/REDIS_PASSWORD", File: "secrets/redis_password"},
	}
	if !reflect.DeepEqual(p.Secrets, want) {
		t.Fatalf("secrets = %+v", p.Secrets)
	}
}

func TestTheContractManifestOfADeployDecodes(t *testing.T) {
	var m Manifest
	if err := json.Unmarshal(contract(t, "deploy_manifest.json"), &m); err != nil {
		t.Fatal(err)
	}
	if len(m.Deploys) != 1 || len(m.Projects) != 2 || !reflect.DeepEqual(m.Networks, []string{"symphony_edge"}) || m.ReservedMemoryMB == 0 {
		t.Fatalf("manifest = %+v", m)
	}
	if m.Adopted == nil || len(m.Adopted) != 0 {
		t.Fatalf("adopted = %#v", m.Adopted)
	}
	d := m.Deploys[0]
	if d.ID != "dep_contract" || d.State != DeployRunning || d.Data != m.Projects[0].Name || d.Migration != "migrate-contract00" || len(d.Images) != 2 {
		t.Fatalf("deploy = %+v", d)
	}
	for _, text := range []string{d.Migration, d.Project.Services[0], "shop-production_default", "DATABASE_URL_FILE"} {
		if !strings.Contains(d.Project.Files["compose.yml"], text) {
			t.Errorf("compose.yml lacks %q:\n%s", text, d.Project.Files["compose.yml"])
		}
	}
	want := []Secret{{Name: "shop/production/DATABASE_URL", File: "secrets/database_url"}, {Name: "shop/production/REDIS_URL", File: "secrets/redis_url"}}
	if !reflect.DeepEqual(d.Project.Secrets, want) {
		t.Fatalf("secrets = %+v", d.Project.Secrets)
	}
}

func TestAReportEncodesAsTheContractReport(t *testing.T) {
	age, cpu := 2000, 1.2
	started := time.Date(2026, 12, 17, 10, 0, 0, 0, time.UTC)
	report := Report{
		Status:         StatusLive,
		HostManifestID: "hmf_contract",
		Services: map[string]string{
			"mayor-profile-staging/postgres": "healthy",
			"mayor-profile-staging/redis":    "healthy",
		},
		Machine: Machine{VCPU: 4, RAMGB: 8, DiskGB: 60, CPUPercent: 3.5, RAMUsedMB: 912, DiskUsedGB: 7.2, VMPlatform: "hyperv"},
		Capacity: &Capacity{
			HostKind: "linux", Platform: "linux-amd64", SlotsTotal: 2, SlotsUsed: 1,
			Capabilities: map[string]string{"node": "24", "android-emulator": "kvm"},
			RunImages:    []string{"ghcr.io/tonypine/symphony-run:0123456789abcdef0123456789abcdef01234567"},
			ClaudeCode: &ClaudeCodeStatus{
				Version: "2.1.337", State: ClaudeCodeRetrying, NextAttemptAt: "2026-12-08T10:00:30Z",
				Error: "downloading Claude Code 2.1.337 for linux-amd64: GET claude: 503 Service Unavailable",
			},
		},
		ServicesAgeMS: &age,
		Runs:          []Run{{RunID: "run-starting", Starting: true}, {RunID: "run-contract"}, {RunID: "run-gone", RunnerGone: true, RunnerEnd: &RunnerEnd{Status: "exit status 1", Output: "symphony_runner: the runner's processes failed (:shutdown)"}}},
		UnclosedPasses: []UnclosedPass{
			{PassID: "run-gone", State: PassStillRunning, HoldsDesktop: true, Programs: []string{"/Users/symphony-sbx-sy-1/QA.app/QA"}, Detail: "QA (pid 7, /Users/symphony-sbx-sy-1/QA.app/QA) still running 5s after SIGKILL"},
			{PassID: "run-unchecked.qa-base", State: PassNotChecked, Detail: "the Android device did not say whether the app is gone"},
			{PassID: "run-closed", State: PassGone, Detail: "the host looked again"},
		},
		AgentVersion: "0.1.0",
		AgentDigest:  "5f2b000000000000000000000000000000000000000000000000000000000000",
		AgentArch:    "amd64",
		HostCommands: true,
		// The whole contract of what an environment's page reads.
		CarriesDeploys: true, CarriesUndo: true, CarriesRemovals: true,
		Deploys: []DeployReport{{
			ID: "dep_contract", Project: "shop-production-abc", State: DeployStarted, Steps: []DeployStep{{Name: DeployStepPull, State: StepDone, StartedAt: started, Seconds: 4}},
			Undo: &UndoReport{State: StepFailed, StartedAt: started, Seconds: 3, Error: "The undo ended with status 1.", Output: "relation does not exist"},
		}},
		Removals: []RemovalReport{{ID: "env_contract", State: RemovalDone}, {ID: "env_stuck", State: RemovalFailed, Error: "shop-old: volume is in use"}},
		Stopping: &[]string{"shop-production-old"},
		Usage: &Usage{
			Now:       map[string]ServiceUsage{"mayor-profile-staging/postgres": {CPUPercent: &cpu, MemoryMB: 53, LimitMB: 1024}, "mayor-profile-staging/redis": {MemoryMB: 9}},
			StorageMB: map[string]int{"mayor-profile-staging/postgres": 48},
			Buckets: []UsageBucket{{SecondsAgo: 420, Services: map[string]BucketServiceUsage{
				"mayor-profile-staging/postgres": {CPUPercent: &UsageRange{Last: 1.2, Highest: 14, HighestSecondsAgo: 300}, MemoryMB: UsageRange{Last: 53, Highest: 88, HighestSecondsAgo: 310}},
				"mayor-profile-staging/redis":    {MemoryMB: UsageRange{Last: 9, Highest: 9, HighestSecondsAgo: 415}},
			}}},
		},
		Contents: &HostContents{Projects: []ProjectContents{
			{Name: "by-hand", Containers: 1},
			{Name: "mayor-profile-staging", Containers: 2, Volumes: []string{"mayor-profile-staging_postgres_data", "mayor-profile-staging_redis_data"}},
		}},
	}
	encoded, err := json.Marshal(report)
	if err != nil {
		t.Fatal(err)
	}
	var got, want any
	if err := json.Unmarshal(encoded, &got); err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(contract(t, "report.json"), &want); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("report = %s", encoded)
	}
}

func TestAMachineReportEncodesAsTheContractMachineReport(t *testing.T) {
	report := Report{
		Status:         StatusLive,
		Services:       map[string]string{},
		Machine:        Machine{VCPU: 12, RAMGB: 32, DiskGB: 931, CPUPercent: 8, RAMUsedMB: 20480, DiskUsedGB: 210},
		AgentVersion:   "0.3.0",
		AgentDigest:    "9c1d000000000000000000000000000000000000000000000000000000000000",
		AgentArch:      "windows-amd64",
		AgentStartedAt: "2026-12-07T09:00:00Z",
		HostVM: &HostVM{
			State: "Running", Heartbeat: "OkApplicationsUnknown", GuestReachable: true, Address: "192.168.231.10",
			LastCommand: &HostVMCommand{Type: "vm.restart", Error: "Start-VM: The virtual machine could not be started."},
		},
	}
	encoded, err := json.Marshal(report)
	if err != nil {
		t.Fatal(err)
	}
	var got, want any
	if err := json.Unmarshal(encoded, &got); err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(contract(t, "machine_report.json"), &want); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("report = %s", encoded)
	}
}

// An agent that knows what is stopping says so when nothing is, apart from one that does not know.
func TestNothingStoppingIsSaidApartFromNotKnown(t *testing.T) {
	for want, stopping := range map[string]*[]string{`"stopping":[]`: {}, "": nil} {
		encoded, err := json.Marshal(Report{Stopping: stopping})
		if err != nil {
			t.Fatal(err)
		}
		if want != "" && !strings.Contains(string(encoded), want) || want == "" && strings.Contains(string(encoded), "stopping") {
			t.Fatalf("report = %s", encoded)
		}
	}
}
