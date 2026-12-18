package agent

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

const liveSite = `{"id":"dep_%","state":"live","project":{"name":"site-%","services":["web"],"files":{"compose.yml":"{}"},"secrets":[]},"images":[]`

// site is a host's manifest with the deploys numbered in live, and more of its fields.
func site(id, more string, live ...string) string {
	var deploys []string
	for _, number := range live {
		deploys = append(deploys, strings.ReplaceAll(liveSite, "%", number)+"}")
	}
	return `{"id":"` + id + `","projects":[],"deploys":[` + strings.Join(deploys, ",") + `]` + more + `}`
}

// undoing is the docker of a siteHost whose every one-shot ended with status 1, and where the project in stuck does not
// go down.
func undoing(host *siteHost, stuck *string, started *int) func(context.Context, string, ...string) ([]byte, error) {
	return func(ctx context.Context, dir string, args ...string) ([]byte, error) {
		command := strings.Join(args, " ")
		switch {
		case *stuck != "" && strings.HasPrefix(command, "compose -p "+*stuck+" ") && strings.Contains(command, " down "):
			return []byte("a container does not stop"), errors.New("exit status 1")
		case strings.HasSuffix(command, " undo-2"):
			*started++
		case strings.HasPrefix(command, "wait"):
			return []byte("1\n"), nil
		case *started > 0 && strings.HasPrefix(command, "ps --all --no-trunc --filter label=com.docker.compose.project=site-2 "):
			return []byte("u1|site-2-undo-2-1|undo-2|/x|exited|Exited (1)|default|\n"), nil
		case *started > 0 && strings.HasPrefix(command, "compose -p site-2 ps "):
			return []byte(`{"Service":"web","State":"running","Health":"healthy"}` + "\n" + `{"ID":"u1","Service":"undo-2","State":"exited","ExitCode":1}`), nil
		}
		return host.run(ctx, dir, args...)
	}
}

func last(fake *symphony) manifest.Report { return fake.reports[len(fake.reports)-1] }

func TestWhatIsStoppingIsSaidByTheManifestAReportNamesAndTheUndoWaitsForIt(t *testing.T) {
	fake := &symphony{manifest: site("hmf_1", "", "1", "2")}
	a, host := siteAgent(t, fake)
	stuck, undone := "", 0
	a.applier.Run = undoing(host, &stuck, &undone)
	a.deployer = a.newDeployer()
	a.Pass(context.Background())
	if report := last(fake); !report.CarriesUndo || !report.CarriesRemovals || report.Stopping == nil || len(*report.Stopping) != 0 {
		t.Fatalf("report %+v", report)
	}

	// The old version is dropped and does not stop: every report that names the manifest says so, the first too.
	stuck = "site-1"
	fake.manifest = strings.Replace(site("hmf_2", "", "2"), `"images":[]`, `"images":[],"undo":"undo-2"`, 1)
	before := len(fake.reports)
	a.Pass(context.Background())
	for _, report := range fake.reports[before:] {
		if report.HostManifestID != "hmf_2" || report.Stopping == nil || !reflect.DeepEqual(*report.Stopping, []string{"site-1"}) || undone != 0 {
			t.Fatalf("report %+v, undone %d", report, undone)
		}
	}
	// A report of another manifest than the one kept does not know.
	var of manifest.Report
	of.HostManifestID = "hmf_1"
	if a.putLeaving(&of); of.Stopping != nil {
		t.Fatalf("stopping %v", *of.Stopping)
	}

	stuck = ""
	for range 2 {
		a.Pass(context.Background())
		report := last(fake)
		if len(*report.Stopping) != 0 || undone != 1 || len(report.Deploys) != 1 || report.Deploys[0].Undo == nil || report.Deploys[0].Undo.State != manifest.StepFailed {
			t.Fatalf("report %+v, undone %d", report, undone)
		}
		// The site is not down for an undo that failed.
		if report.Status != manifest.StatusLive || report.Deploys[0].State != manifest.DeployStarted || !reflect.DeepEqual(report.Services, map[string]string{"site-2/web": "healthy"}) {
			t.Fatalf("%s %q, %v", report.Status, report.Error, report.Services)
		}
	}
}

// The version an undo replaced is still named while its old address is taken down: the undo waits for it to go.
func TestTheUndoWaitsForAnotherDeployOfTheSameData(t *testing.T) {
	undoing := manifest.Deploy{ID: "dep_2", Data: "shop", Undo: "undo-2"}
	if !sharesData(manifest.Manifest{Deploys: []manifest.Deploy{{ID: "dep_1", Data: "shop"}, undoing}}) {
		t.Fatal("the undo would run beside the version it replaced")
	}
	if sharesData(manifest.Manifest{Deploys: []manifest.Deploy{{ID: "dep_9", Data: "other"}, undoing, {ID: "dep_8"}}}) {
		t.Fatal("another environment's deploy holds it up")
	}
}

// An undo that ended is no longer to run, and its stopped container still says nothing of the site.
func TestAnUndoThatEndedIsNoServiceOfTheSite(t *testing.T) {
	services := map[string]string{"site-2/web": "healthy", "site-2/undo-2": "stopped"}
	leaveOutUndos(manifest.Manifest{Deploys: []manifest.Deploy{{Project: manifest.Project{Name: "site-2"}, UndoService: "undo-2"}}}, services)
	if status, cause := Status(services); status != manifest.StatusLive {
		t.Fatalf("%s: %s", status, cause)
	}
}

// A version a person put up by hand is the replaced one too: the undo waits until it went.
func TestTheUndoWaitsForTheProjectStartedByHand(t *testing.T) {
	adopted := `,"adopted":[{"project":"data","folder":"/elsewhere","services":[],"joins":[],"remove":true}]`
	fake := &symphony{manifest: strings.Replace(site("hmf_1", adopted, "2"), `"images":[]`, `"images":[],"undo":"undo-2"`, 1)}
	a, host := siteAgent(t, fake)
	stuck, undone := "", 0
	a.applier.Run = undoing(host, &stuck, &undone)
	a.deployer = a.newDeployer()
	a.Pass(context.Background())
	if report := last(fake); report.Adopted[0].State != manifest.AdoptedFailed || undone != 0 {
		t.Fatalf("adopted %+v, undone %d", report.Adopted, undone)
	}
	fake.manifest = strings.Replace(fake.manifest, "/elsewhere", "/opt/data", 1)
	a.Pass(context.Background())
	if report := last(fake); report.Adopted[0].State != manifest.AdoptedRemoved || undone != 1 {
		t.Fatalf("adopted %+v, undone %d", report.Adopted, undone)
	}
}

func TestARemovalThatFailsIsSaidAndTheRestOfTheManifestIsCarriedOut(t *testing.T) {
	fake := &symphony{manifest: site("hmf_1", "", "1", "2")}
	a, host := siteAgent(t, fake)
	a.Pass(context.Background())

	inUse := true
	a.applier.Run = func(ctx context.Context, dir string, args ...string) ([]byte, error) {
		command := strings.Join(args, " ")
		if strings.HasPrefix(command, "volume ls --format") && strings.HasSuffix(command, "project=site-1") && inUse {
			return []byte("site-1_data|site-1\n"), nil
		}
		if command == "volume rm site-1_data" {
			return []byte("volume is in use"), errors.New("exit status 1")
		}
		return host.run(ctx, dir, args...)
	}
	a.deployer = a.newDeployer()
	host.changes = nil
	fake.manifest = site("hmf_2", `,"removals":[{"id":"env_1","projects":["site-1"]}]`, "2", "3")
	a.Pass(context.Background())
	report := last(fake)
	if len(report.Removals) != 1 || report.Removals[0].State != manifest.RemovalFailed || !strings.Contains(report.Removals[0].Error, "site-1: its volumes could not be removed: exit status 1: volume is in use") {
		t.Fatalf("removals %+v", report.Removals)
	}
	if report.Status != manifest.StatusLive || len(report.Deploys) != 2 || len(*report.Stopping) != 0 || !slices.Contains(host.changes, "compose -p site-3 up -d --pull never") {
		t.Fatalf("report %+v\n%s", report, strings.Join(host.changes, "\n"))
	}

	// The next pass tries again, with no new manifest.
	inUse = false
	a.Pass(context.Background())
	if report := last(fake); !reflect.DeepEqual(report.Removals, []manifest.RemovalReport{{ID: "env_1", State: manifest.RemovalDone}}) {
		t.Fatalf("removals %+v", report.Removals)
	}
	if _, err := os.Stat(filepath.Join(a.StateDir, "projects", "site-1")); !os.IsNotExist(err) {
		t.Fatalf("site-1's folder: %v", err)
	}
	fake.manifest = site("hmf_3", "", "2", "3")
	a.Pass(context.Background())
	if report := last(fake); len(report.Removals) != 0 {
		t.Fatalf("removals %+v", report.Removals)
	}
}

// A removal asked for again is answered by this attempt only: the last pass's failure is not said of it.
func TestARemovalAskedAgainForgetsWhatWasSaidOfTheAttemptBefore(t *testing.T) {
	fake := &symphony{manifest: site("hmf_1", `,"removals":[{"id":"env_1","attempt":1,"projects":["../x"]}]`, "2")}
	a, _ := siteAgent(t, fake)
	a.Pass(context.Background())
	if report := last(fake); len(report.Removals) != 1 || report.Removals[0].State != manifest.RemovalFailed || report.Removals[0].Attempt != 1 {
		t.Fatalf("removals %+v", report.Removals)
	}
	a.keepManifest(manifest.Manifest{ID: "hmf_2", Removals: []manifest.Removal{{ID: "env_1", Attempt: 2}}})
	report := manifest.Report{}
	a.putLeaving(&report)
	if len(report.Removals) != 0 {
		t.Fatalf("the first attempt's failure is still said: %+v", report.Removals)
	}
}

// A host whose memory is all promised says 0 slots from the first report that names the manifest.
func TestAHostWhoseMemoryIsPromisedReportsNoSlots(t *testing.T) {
	fake := &symphony{manifest: site("hmf_1", `,"reserved_memory_mb":8192`)}
	a, _ := siteAgent(t, fake)
	driver := &sandboxes{}
	a.Sandboxes, a.MaxSlots = driver, 4
	a.runs.Sandboxes = driver
	a.Pass(context.Background())
	for _, report := range fake.reports {
		told, _ := json.Marshal(report.Capacity)
		if report.HostManifestID != "hmf_1" || !strings.Contains(string(told), `"slots_total":0`) {
			t.Fatalf("%s: capacity %s", report.HostManifestID, told)
		}
	}
}
