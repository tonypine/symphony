package manifest

import (
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"slices"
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
	if p.Name != "storefront-staging" || !reflect.DeepEqual(p.Services, []string{"postgres", "redis"}) {
		t.Fatalf("project = %+v", p)
	}
	if !strings.Contains(p.Files["compose.yml"], "postgres_password") {
		t.Fatalf("compose.yml = %q", p.Files["compose.yml"])
	}
	if !reflect.DeepEqual(m.Removals, []Removal{{ID: "env_contract", Projects: []string{"shop-preview", "shop-preview-abc"}}}) {
		t.Fatalf("removals = %+v", m.Removals)
	}
	want := []Secret{
		{Name: "storefront/staging/POSTGRES_PASSWORD", File: "secrets/postgres_password"},
		{Name: "storefront/staging/REDIS_PASSWORD", File: "secrets/redis_password"},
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
	want := []Secret{
		{Name: "shop/production/FILE_STORAGE_ACCESS_KEY_ID", File: "secrets/file_storage_access_key_id"},
		{Name: "shop/production/FILE_STORAGE_SECRET_ACCESS_KEY", File: "secrets/file_storage_secret_access_key"},
		{Name: "shop/production/DATABASE_URL", File: "secrets/database_url"},
		{Name: "shop/production/REDIS_URL", File: "secrets/redis_url"},
	}
	if !reflect.DeepEqual(d.Project.Secrets, want) {
		t.Fatalf("secrets = %+v", d.Project.Secrets)
	}
}

func TestTheContractOfAMoveIsDecodedAndReported(t *testing.T) {
	var fixture struct {
		Deploy   Deploy          `json:"deploy"`
		SiteData []SiteData      `json:"site_data"`
		Report   json.RawMessage `json:"report"`
	}
	if err := json.Unmarshal(contract(t, "move.json"), &fixture); err != nil {
		t.Fatal(err)
	}
	if !fixture.Deploy.Hold || !reflect.DeepEqual(fixture.Deploy.Idle, []string{"worker-contract00"}) {
		t.Fatalf("deploy = %+v", fixture.Deploy)
	}
	// The manifest of the old host names the page's image to pull ahead.
	var old Manifest
	if err := json.Unmarshal(contract(t, "move.json"), &old); err != nil || !reflect.DeepEqual(old.PullAhead, []string{"nginx:1.30.9-alpine"}) {
		t.Fatalf("pull ahead = %v, %v", old.PullAhead, err)
	}
	// The new host's data while the version runs on it before the site is there for good.
	var agreed struct {
		Enforced struct {
			SiteData []SiteData `json:"site_data"`
			Report   Report     `json:"report"`
		} `json:"enforced"`
	}
	if err := json.Unmarshal(contract(t, "move.json"), &agreed); err != nil || !agreed.Enforced.SiteData[0].Enforced || !agreed.Enforced.Report.SiteData[0].Enforced {
		t.Fatalf("enforced = %+v, %v", agreed, err)
	}
	want := []SiteData{{ID: "mov_contract", Project: "shop-production", Services: []string{"postgres", "redis"}, State: SiteDataReadOnly}}
	if !reflect.DeepEqual(fixture.SiteData, want) {
		t.Fatalf("site data = %+v", fixture.SiteData)
	}
	encoded, err := json.Marshal(Report{MovesSites: true, SiteData: []SiteDataReport{{ID: "mov_contract", Project: "shop-production", State: SiteDataReadOnly}}})
	if err != nil {
		t.Fatal(err)
	}
	var said, wanted map[string]any
	if json.Unmarshal(encoded, &said) != nil || json.Unmarshal(fixture.Report, &wanted) != nil {
		t.Fatal("a report does not read")
	}
	for key, value := range wanted {
		if !reflect.DeepEqual(said[key], value) {
			t.Errorf("%s = %v, want %v", key, said[key], value)
		}
	}
}

// The maintenance page a move starts on the old host is a project like any other, which reaches nothing of the site's:
// only the edge network, under the public service's name, and no secret.
func TestTheContractOfAMaintenancePageIsAPlainProject(t *testing.T) {
	var fixture struct {
		Maintenance Project `json:"maintenance"`
	}
	if err := json.Unmarshal(contract(t, "move.json"), &fixture); err != nil {
		t.Fatal(err)
	}
	page := fixture.Maintenance
	if page.Name != "shop-production-maintenance" || !reflect.DeepEqual(page.Services, []string{"maintenance"}) || len(page.Secrets) != 0 {
		t.Fatalf("page = %+v", page)
	}
	var compose struct {
		Services map[string]struct {
			Networks map[string]struct {
				Aliases []string `json:"aliases"`
			} `json:"networks"`
			Volumes []string `json:"volumes"`
		} `json:"services"`
	}
	if err := json.Unmarshal([]byte(page.Files["compose.yml"]), &compose); err != nil {
		t.Fatal(err)
	}
	service := compose.Services["maintenance"]
	if len(service.Networks) != 1 || !reflect.DeepEqual(service.Networks["edge"].Aliases, []string{"site-contract00"}) {
		t.Fatalf("networks = %+v", service.Networks)
	}
	if !reflect.DeepEqual(service.Volumes, []string{"./maintenance.conf:/etc/nginx/conf.d/default.conf:ro"}) {
		t.Fatalf("volumes = %v", service.Volumes)
	}
	for _, text := range []string{"listen 3000 default_server;", "add_header Retry-After 120 always;", "return 503 '"} {
		if !strings.Contains(page.Files["maintenance.conf"], text) {
			t.Errorf("maintenance.conf lacks %q:\n%s", text, page.Files["maintenance.conf"])
		}
	}
}

func TestAReportEncodesAsTheContractReport(t *testing.T) {
	age, available, cpu := 2000, 5120, 1.2
	started := time.Date(2026, 12, 17, 10, 0, 0, 0, time.UTC)
	report := Report{
		Status:         StatusLive,
		HostManifestID: "hmf_contract",
		Services: map[string]string{
			"storefront-staging/postgres": "healthy",
			"storefront-staging/redis":    "healthy",
		},
		Machine: Machine{VCPU: 4, RAMGB: 8, DiskGB: 60, CPUPercent: figure(3.5), RAMUsedMB: figure(912), DiskUsedGB: figure(7.2), VMPlatform: "hyperv"},
		Capacity: &Capacity{
			HostKind: "linux", Platform: "linux-amd64", SlotsTotal: 2, SlotsUsed: 2, PlacesByRuns: true, Sandboxes: []string{"mayor-profile-SY-1"}, MemoryAvailableMB: &available,
			Capabilities: map[string]string{"node": "24", "android-emulator": "kvm"},
			RunImages:    []string{"ghcr.io/tonypine/symphony-run:0123456789abcdef0123456789abcdef01234567"},
			ClaudeCode: &ClaudeCodeStatus{
				Version: "2.1.337", State: ClaudeCodeRetrying, NextAttemptAt: "2026-12-08T10:00:30Z",
				Error: "downloading Claude Code 2.1.337 for linux-amd64: GET claude: 503 Service Unavailable",
			},
		},
		ServicesAgeMS: &age,
		Runs:          []Run{{RunID: "run-starting", Starting: true}, {RunID: "run-contract"}, {RunID: "run-gone", RunnerGone: true, RunnerEnd: &RunnerEnd{Status: "exit status 1", Output: "symphony_runner: the runner's processes failed (:shutdown)"}}, {RunID: "run-cut-off", RunnerGone: true, HostRestarted: true}, {RunID: "run-stopped", RunnerGone: true, OutOfMemoryMB: 5210, GuaranteedMemoryMB: 2048}},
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
		Removals:    []RemovalReport{{ID: "env_contract", State: RemovalDone}, {ID: "env_stuck", State: RemovalFailed, Error: "shop-old: volume is in use"}},
		Stopping:    &[]string{"shop-production-old"},
		FileStorage: &FileStorageReadiness{Ready: true, RoomGB: 42},
		Usage: &Usage{
			Now:       map[string]ServiceUsage{"storefront-staging/postgres": {CPUPercent: &cpu, MemoryMB: 53, LimitMB: 1024}, "storefront-staging/redis": {MemoryMB: 9}},
			StorageMB: map[string]int{"storefront-staging/postgres": 48},
			Buckets: []UsageBucket{{SecondsAgo: 420, Services: map[string]BucketServiceUsage{
				"storefront-staging/postgres": {CPUPercent: &UsageRange{Last: 1.2, Highest: 14, HighestSecondsAgo: 300}, MemoryMB: UsageRange{Last: 53, Highest: 88, HighestSecondsAgo: 310}},
				"storefront-staging/redis":    {MemoryMB: UsageRange{Last: 9, Highest: 9, HighestSecondsAgo: 415}},
			}}},
		},
		Contents: &HostContents{Projects: []ProjectContents{
			{Name: "by-hand", Containers: 1},
			{Name: "storefront-staging", Containers: 2, Volumes: []string{"storefront-staging_postgres_data", "storefront-staging_redis_data"}},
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

// encodedKeys is value as it is sent, by its top-level keys.
func encodedKeys(t *testing.T, value any) map[string]any {
	t.Helper()
	encoded, err := json.Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	var keys map[string]any
	if err := json.Unmarshal(encoded, &keys); err != nil {
		t.Fatal(err)
	}
	return keys
}

func TestTheContractVolumeOfAProjectDecodesAndEncodesBack(t *testing.T) {
	var fixture struct {
		Project Project `json:"file_storage_project"`
	}
	var wanted struct {
		Project map[string]any `json:"file_storage_project"`
	}
	data := contract(t, "manifest.json")
	if json.Unmarshal(data, &fixture) != nil || json.Unmarshal(data, &wanted) != nil {
		t.Fatal("the contract manifest does not read")
	}
	want := []Volume{{Name: "storefront-preview_file-storage_data", Service: "file-storage", SizeLimitMB: 5120}}
	if !reflect.DeepEqual(fixture.Project.Volumes, want) {
		t.Fatalf("volumes = %+v", fixture.Project.Volumes)
	}
	if got := encodedKeys(t, fixture.Project)["volumes"]; !reflect.DeepEqual(got, wanted.Project["volumes"]) {
		t.Fatalf("volumes = %v, want %v", got, wanted.Project["volumes"])
	}
}

func TestAProjectWithoutVolumesEncodesWithoutThem(t *testing.T) {
	for _, name := range []string{"manifest.json", "deploy_manifest.json"} {
		var m Manifest
		if err := json.Unmarshal(contract(t, name), &m); err != nil {
			t.Fatal(err)
		}
		for _, project := range m.Projects {
			if slices.Contains(project.Services, "file-storage") {
				continue
			}
			if volumes, said := encodedKeys(t, project)["volumes"]; said || project.Volumes != nil {
				t.Errorf("%s: the volumes of %s = %v", name, project.Name, volumes)
			}
		}
	}
}

func TestTheContractMoveOfFileStorageDecodesAndEncodesBack(t *testing.T) {
	var fixture struct {
		FileStorage struct {
			SiteData []SiteData `json:"site_data"`
		} `json:"file_storage"`
	}
	var wanted struct {
		FileStorage struct {
			SiteData []map[string]any `json:"site_data"`
		} `json:"file_storage"`
	}
	data := contract(t, "move.json")
	if json.Unmarshal(data, &fixture) != nil || json.Unmarshal(data, &wanted) != nil {
		t.Fatal("the contract move does not read")
	}
	want := []SiteData{{ID: "mov_contract", Project: "shop-production", Services: []string{"file-storage", "postgres", "redis"}, State: SiteDataReadOnly}}
	if !reflect.DeepEqual(fixture.FileStorage.SiteData, want) {
		t.Fatalf("site data = %+v", fixture.FileStorage.SiteData)
	}
	if got := encodedKeys(t, fixture.FileStorage.SiteData[0]); !reflect.DeepEqual(got, wanted.FileStorage.SiteData[0]) {
		t.Fatalf("site data = %v", got)
	}
}

func TestTheFileStorageOfTheContractReportDecodes(t *testing.T) {
	var report Report
	if err := json.Unmarshal(contract(t, "report.json"), &report); err != nil {
		t.Fatal(err)
	}
	if want := (&FileStorageReadiness{Ready: true, RoomGB: 42}); !reflect.DeepEqual(report.FileStorage, want) {
		t.Fatalf("file storage = %+v", report.FileStorage)
	}
}

// A report from an agent before file storage says nothing of it, apart from a host with no room or not ready.
func TestAReportWithoutFileStorageSaysNothingOfIt(t *testing.T) {
	var report Report
	if err := json.Unmarshal([]byte(`{"status":"live"}`), &report); err != nil || report.FileStorage != nil {
		t.Fatalf("file storage = %+v, %v", report.FileStorage, err)
	}
	if said, there := encodedKeys(t, report)["file_storage"]; there {
		t.Fatalf("file storage = %v", said)
	}
	for want, readiness := range map[string]FileStorageReadiness{
		`{"ready":true,"room_gb":0}`:                                    {Ready: true},
		`{"ready":false,"reason":"it has no loop devices","room_gb":0}`: {Reason: "it has no loop devices"},
	} {
		if encoded, err := json.Marshal(readiness); err != nil || string(encoded) != want {
			t.Errorf("file storage = %s, want %s (%v)", encoded, want, err)
		}
	}
}

func TestAMachineReportEncodesAsTheContractMachineReport(t *testing.T) {
	first := HostVM{
		Name: "symphony-host", State: "Running", Heartbeat: "OkApplicationsUnknown", GuestReachable: true, Address: "192.168.231.10",
		LastCommand: &HostVMCommand{Type: "vm.restart", Error: "Start-VM: The virtual machine could not be started."},
	}
	report := Report{
		Status:         StatusLive,
		Services:       map[string]string{},
		Machine:        Machine{VCPU: 12, RAMGB: 32, DiskGB: 931, CPUPercent: figure(8), RAMUsedMB: figure(20480), DiskUsedGB: figure(210)},
		AgentVersion:   "0.3.0",
		AgentDigest:    "9c1d000000000000000000000000000000000000000000000000000000000000",
		AgentArch:      "windows-amd64",
		AgentStartedAt: "2026-12-07T09:00:00Z",
		HostVM:         &first,
		HostVMs: &[]HostVM{first, {
			HostID: "hst_second", Name: "android", Stopped: true, State: "Off", Heartbeat: "NoContact", Address: "192.168.231.11",
			CPUCores: 4, MemoryGB: 4, DiskGB: 100,
			EarlierFailures: []*HostVMCommand{{Type: "vm.reconfigure", Error: "Resize-VHD: the disk is in use."}},
		}, {
			HostID: "hst_third", Name: "linux-3", State: "Running", Heartbeat: "OkApplicationsUnknown", Deleting: true,
		}, {
			HostID: "hst_fourth", Name: "linux-4", State: "Deleted", Deleted: true, LastCommand: &HostVMCommand{Type: "vm.delete", OK: true, StepID: "vms_4"},
		}},
		DeletesVMs: true,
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

func figure(value float64) *float64 { return &value }

func megabytes(value int) *int { return &value }

// How much is in use is left out when it was not read: a zero would say the host is idle.
func TestAFigureNotReadIsLeftOut(t *testing.T) {
	body, err := json.Marshal(Machine{VCPU: 8})
	if err != nil || string(body) != `{"vcpu":8}` {
		t.Fatalf("%s %v", body, err)
	}
	if body, _ := json.Marshal(Machine{VCPU: 8, CPUPercent: figure(0)}); string(body) != `{"vcpu":8,"cpu_percent":0}` {
		t.Fatalf("a host measured idle says so: %s", body)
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

// A Mac whose first VM a person deleted: no host VM is said as an empty list, and what it made on demand beside.
func TestAMacsReportEncodesAsTheContractMacReport(t *testing.T) {
	report := Report{
		Status: StatusLive, Services: map[string]string{}, Machine: Machine{VCPU: 12, RAMGB: 32, DiskGB: 931},
		AgentVersion: "0.3.0", AgentDigest: "9c1d000000000000000000000000000000000000000000000000000000000000", AgentArch: "darwin-arm64", AgentStartedAt: "2026-12-07T09:00:00Z",
		HostVMs: &[]HostVM{}, DeletesVMs: true, FirstVMDeleted: true,
		MacosVMs: &[]MacosVM{{
			Name: "symphony-ticket-greet-01MA098SYBNEAD3PP5SMV4CQD6", Kind: MacosVMForTicket, Key: "greet-01MA098SYBNEAD3PP5SMV4CQD6", State: MacosVMOn,
			Since: "2026-12-24T02:51:02Z", MadeAt: "2026-12-24T02:48:40Z", CPU: 6, MemoryMB: 8192, DiskGB: 79,
		}, {
			Name: "symphony-job-greet", Kind: MacosVMForJobs, Key: "greet", State: MacosVMDeleting,
			Since: "2026-12-24T02:51:02Z", MadeAt: "2026-12-24T02:49:10Z", CPU: 8, MemoryMB: 6144, DiskGB: 81, Failed: "tart delete: the VM is locked",
		}},
		MacosImage: &MacosImage{Reference: "ghcr.io/cirruslabs/macos-tahoe-xcode@sha256:71d9dc1d6c46", MacosVersion: "26.2", XcodeVersion: "26.6", DiskGB: 77,
			Copy: MacosCopy{State: MacosCopyFailed, Failed: "the disk is full"}},
		UsageMinutes: []UsageMinute{{
			Minute: "2026-12-24T02:50:00Z", SecondsAgo: 95, Cores: 12, MemoryMB: 32768,
			Whole: []WholeReading{{Second: 1, CPUCores: figure(0.4), MemoryMB: megabytes(9120)}},
		}, {
			VM: "symphony-job-greet", Kind: MacosVMForJobs, Minute: "2026-12-24T02:50:00Z", SecondsAgo: 95, Cores: 8, MemoryMB: 6144, WorkIDs: []string{"rnr_1"},
			Whole: []WholeReading{
				{CPUCores: figure(5.25), MemoryMB: megabytes(4210), SwapMB: megabytes(0), SwappedOutMB: figure(0), DiskFreeGB: figure(31.5)},
				{Second: 1, CPUCores: figure(6.5), MemoryMB: megabytes(4300), SwapMB: megabytes(12), SwappedOutMB: figure(32.5), DiskFreeGB: figure(31.25)},
			},
			Processes: []ProcessReading{{
				Second: 5, Work: Use{CPUCores: 3.5, MemoryMB: 2900}, Serving: Use{CPUCores: 0.5, MemoryMB: 640}, Other: Use{CPUCores: 1.5, MemoryMB: 510},
				OtherMost: []ProcessUse{{Name: "mds_stores", Use: Use{CPUCores: 1.25, MemoryMB: 180}}},
				WorkItems: &[]WorkItemUse{{WorkItem: WorkItem{ID: "rnr_1", Kind: WorkItemGitHubJob}, Use: Use{CPUCores: 3.5, MemoryMB: 2900}}},
			}},
		}},
		VMDiagnostics: []VMDiagnostic{{VM: "symphony-job-greet", Name: "mds_stores_2026-12-24-024500_job.diag", Text: "Event: cpu usage"}},
	}
	encoded, err := json.Marshal(report)
	if err != nil {
		t.Fatal(err)
	}
	var got, want any
	if err := json.Unmarshal(encoded, &got); err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(contract(t, "mac_report.json"), &want); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("report = %s", encoded)
	}
}
