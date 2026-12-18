package agent

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/apply"
	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/machine"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/selfupdate"
)

// siteHost is the docker of a host with the hand-made data project `data`, whose one container is healthy,
// and where a deploy's project comes up healthy. It keeps the commands that change something.
type siteHost struct {
	mu      sync.Mutex
	changes []string
	// secret is the file the data project's password is mounted from; joinFails fails its network's join.
	secret    string
	joinFails bool
	// sick is a project one of whose services is unhealthy, so that Compose refuses to bring up what needs it.
	sick string
	// bare has the data project's container on Symphony's network already, with no alias there.
	bare bool
	// unread is a project whose containers docker does not list.
	unread string
}

func (h *siteHost) run(_ context.Context, _ string, args ...string) ([]byte, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	command := strings.Join(args, " ")
	if strings.HasPrefix(command, "network connect") && h.joinFails {
		return []byte("no such network"), errors.New("exit status 1")
	}
	if h.unread != "" && strings.HasPrefix(command, "compose -p "+h.unread+" ") && strings.Contains(command, " ps ") {
		return []byte("Cannot connect to the Docker daemon"), errors.New("exit status 1")
	}
	if h.sick != "" && strings.HasPrefix(command, "compose -p "+h.sick+" ") {
		if strings.Contains(command, " ps ") {
			return []byte(`{"Service":"web","State":"running","Health":"unhealthy"}`), nil
		}
		return []byte("dependency failed to start: container web is unhealthy"), errors.New("exit status 1")
	}
	switch {
	case strings.HasPrefix(command, "image inspect"):
		return []byte("No such image"), errors.New("exit status 1")
	case h.bare && strings.HasPrefix(command, "ps --all --no-trunc") && strings.Contains(command, "project=data "):
		return []byte("c1|data-db-1|db|/opt/data|running|Up 2 hours (healthy)|data_default,symphony_edge|\n"), nil
	case h.bare && strings.HasPrefix(command, "inspect --format {{json .NetworkSettings.Networks}}"):
		return []byte(`{"symphony_edge":{"Aliases":null,"DNSNames":["data-db-1","c1"]}}`), nil
	case strings.HasPrefix(command, "ps --all --no-trunc") && strings.Contains(command, "project=data "):
		return []byte("c1|data-db-1|db|/opt/data|running|Up 2 hours (healthy)|data_default|\n"), nil
	case strings.HasPrefix(command, "inspect "):
		return []byte(fmt.Sprintf(`{"Id":"c1","Name":"/data-db-1","State":{"Status":"running"},"Config":{"Image":"postgres:17-alpine","Labels":{"com.docker.compose.service":"db"}},"Mounts":[{"Type":"bind","Source":%q,"Destination":"/run/secrets/password"}]}`, h.secret)), nil
	case strings.Contains(command, " ps "):
		return []byte(`{"Service":"web","State":"running","Health":"healthy"}`), nil
	case strings.HasPrefix(command, "compose"), strings.HasPrefix(command, "network create"), strings.HasPrefix(command, "network connect"), strings.HasPrefix(command, "stop "), strings.HasPrefix(command, "rm "):
		h.changes = append(h.changes, command)
	}
	return nil, nil
}

const image = "ghcr.io/example/web@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

const siteManifest = `{"id":"hmf_2","networks":["symphony_edge"],"reserved_memory_mb":4096,
"projects":[{"name":"symphony_edge","services":["web"],"files":{"compose.yml":"{}"},"secrets":[]}],
"adopted":[{"project":"data","folder":"/opt/data","services":["db"],"joins":[{"service":"db","network":"symphony_edge"}]}],
"deploys":[{"id":"dep_1","state":"running","project":{"name":"site-1","services":["web"],"files":{"compose.yml":"{}"},"secrets":[]},"images":["` + image + `"],"data":"data"}]}`

func siteAgent(t *testing.T, fake *symphony) (*Agent, *siteHost) {
	t.Helper()
	a, _ := setup(t, fake, &docker{})
	host := &siteHost{secret: filepath.Join(t.TempDir(), "password")}
	a.Docker = host.run
	a.PullDigest = func(context.Context, string, sandbox.RegistryCredential) error { return nil }
	if err := a.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	return a, host
}

func TestAPassBringsUpTheNetworkTheKeptProjectTheHostsOwnThenTheDeploy(t *testing.T) {
	fake := &symphony{manifest: siteManifest}
	a, host := siteAgent(t, fake)
	var pulled []string
	a.PullDigest = func(_ context.Context, image string, credential sandbox.RegistryCredential) error {
		pulled = append(pulled, image+" as "+credential.Username)
		return nil
	}
	a.Pass(context.Background())

	want := []string{
		"network create symphony_edge",
		"network connect --gw-priority=-1 symphony_edge c1",
		"network create symphony_edge",
		"compose -p symphony_edge up -d --remove-orphans",
		"compose -p site-1 up -d --wait --wait-timeout 300 --pull never",
	}
	if !reflect.DeepEqual(host.changes, want) {
		t.Fatalf("changes:\n%s", strings.Join(host.changes, "\n"))
	}
	if !reflect.DeepEqual(pulled, []string{image + " as puller"}) || !reflect.DeepEqual(fake.pulls, []string{"asked for dep_1"}) {
		t.Fatalf("pulled %v, asked %v", pulled, fake.pulls)
	}
	last := fake.reports[len(fake.reports)-1]
	if !last.CarriesDeploys || len(last.Deploys) != 1 || last.Deploys[0].State != manifest.DeployStarted || last.Deploys[0].Project != "site-1" {
		t.Fatalf("deploys %+v", last.Deploys)
	}
	if !reflect.DeepEqual(last.Adopted, []manifest.AdoptedReport{{Project: "data", State: manifest.AdoptedKept}}) {
		t.Fatalf("adopted %+v", last.Adopted)
	}
	for _, service := range []string{"symphony_edge/web", "data/db", "site-1/web"} {
		if _, ok := last.Services[service]; !ok {
			t.Errorf("%s is not among the services %v", service, last.Services)
		}
	}
}

// Symphony's connector would take a share of the traffic to a name that is not there: it does not start, and one
// that runs already is left, with all that comes after it.
func TestTheConnectorDoesNotStartBesideASiteItCanNotReach(t *testing.T) {
	fake := &symphony{manifest: strings.Replace(siteManifest, `"network":"symphony_edge"}`, `"network":"symphony_edge","alias":"db"}`, 1)}
	a, host := siteAgent(t, fake)
	host.bare = true
	a.Pass(context.Background())
	starts := func() bool {
		return slices.ContainsFunc(host.changes, func(change string) bool { return strings.HasPrefix(change, "compose -p symphony_edge up") })
	}
	last := fake.reports[len(fake.reports)-1]
	if starts() || !strings.Contains(last.Deploys[0].Error, "data: db is on the network symphony_edge without the alias db") || !reflect.DeepEqual(last.Adopted[0].Aliases, map[string]bool{"db": false}) {
		t.Fatalf("%+v\n%s", last, strings.Join(host.changes, "\n"))
	}
	host.bare = false
	a.Pass(context.Background())
	if !starts() {
		t.Fatalf("not started: %s", strings.Join(host.changes, "\n"))
	}
	host.bare, host.changes = true, nil
	a.Pass(context.Background())
	if last := fake.reports[len(fake.reports)-1]; !starts() || slices.ContainsFunc(host.changes, func(change string) bool { return strings.HasPrefix(change, "network connect") }) {
		t.Fatalf("%+v\n%s", last, strings.Join(host.changes, "\n"))
	}
}

// A manifest that says nothing of deploys comes from a Symphony that knows none: the site stays.
func TestAManifestThatSaysNothingOfDeploysTakesNoneDown(t *testing.T) {
	fake := &symphony{manifest: siteManifest}
	a, host := siteAgent(t, fake)
	a.Pass(context.Background())

	host.changes = nil
	fake.manifest = `{"id":"hmf_3","projects":[]}`
	a.Pass(context.Background())
	if len(host.changes) != 0 {
		t.Fatalf("changes:\n%s", strings.Join(host.changes, "\n"))
	}
	// Nor does it come down by the agent that Symphony serves, which knows no more of it.
	a.Executable = filepath.Join(t.TempDir(), "agent")
	served := update(t, selfupdate.Arch(), sha("an older build"))
	if err := a.handleHostCommand(context.Background(), served); !declined(err) || !strings.Contains(err.Error(), "would take down site-1, symphony_edge") {
		t.Fatalf("an update from it: %v", err)
	}
	fake.manifest = siteManifest
	if err := a.spares(context.Background()); err != nil {
		t.Fatalf("an update from a Symphony that knows deploys: %v", err)
	}
	// A manifest this agent can't read may be what the update is for.
	fake.manifest = `{"id":"hmf_9","deploys":{"a":"newer shape"}}`
	if err := a.spares(context.Background()); err != nil {
		t.Fatalf("an update for a manifest it can't read: %v", err)
	}
	// One that did not come says nothing of which Symphony it is.
	for _, answer := range []struct {
		status int
		body   string
	}{{http.StatusServiceUnavailable, "starting"}, {http.StatusOK, "<html>starting</html>"}, {http.StatusOK, ""}} {
		fake.manifestStatus, fake.manifest = answer.status, answer.body
		if err := a.handleHostCommand(context.Background(), served); !declined(err) || !strings.Contains(err.Error(), "could not be read") {
			t.Fatalf("an update while the manifest answers %d %q: %v", answer.status, answer.body, err)
		}
	}
	fake.manifestStatus = 0

	host.changes = nil
	fake.manifest = `{"id":"hmf_4","projects":[],"deploys":[]}`
	a.Pass(context.Background())
	if got := strings.Join(host.changes, "\n"); got != "compose -p site-1 --profile * down --remove-orphans\ncompose -p symphony_edge --profile * down --remove-orphans" {
		t.Fatalf("changes:\n%s", got)
	}
}

// What is broken is what a fix is deployed for: the connector and every other service are said as they are, all
// through the fix's own start.
func TestALiveVersionThatCanNotBeBroughtUpHidesNothingElse(t *testing.T) {
	live := `{"id":"dep_0","state":"started","project":{"name":"site-0","services":["web"],"files":{"compose.yml":"{}"},"secrets":[]},"images":[]}`
	fake := &symphony{manifest: strings.Replace(siteManifest, `"deploys":[`, `"deploys":[`+live+",", 1)}
	a, host := siteAgent(t, fake)
	host.sick = "site-0"
	want := map[string]string{"symphony_edge/web": "healthy", "data/web": "healthy", "data/db": "missing", "site-0/web": "unhealthy", "site-1/web": "healthy"}
	for pass := range 2 {
		a.Pass(context.Background())
		last := fake.reports[len(fake.reports)-1]
		if last.Status != manifest.StatusFailed || !strings.Contains(last.Error, "site-0: ") || !strings.Contains(last.Error, "dependency failed to start") {
			t.Fatalf("pass %d: %s %q", pass, last.Status, last.Error)
		}
		if !reflect.DeepEqual(last.Services, want) {
			t.Fatalf("pass %d: services %v", pass, last.Services)
		}
		if deploy := last.Deploys[1]; deploy.ID != "dep_1" || deploy.State != manifest.DeployStarted {
			t.Fatalf("pass %d: the fix is %+v", pass, deploy)
		}
	}
	// Nor does the report that the next pass began, or the heartbeat of one that takes long.
	if begun := fake.reports[len(fake.reports)-2]; begun.Status != manifest.StatusApplying || !reflect.DeepEqual(begun.Services, want) {
		t.Fatalf("begun %+v", begun)
	}
	// Each says when that was read: one that repeats it, how long ago.
	if begun, last := fake.reports[len(fake.reports)-2], fake.reports[len(fake.reports)-1]; *begun.ServicesAgeMS > 5000 || *last.ServicesAgeMS > 5000 {
		t.Fatalf("ages %d, %d", *begun.ServicesAgeMS, *last.ServicesAgeMS)
	}
	a.heartbeat.last.ServicesReadAt = time.Now().Add(-90 * time.Second)
	a.heartbeat.applying = "hmf_2"
	a.Heartbeat(context.Background(), time.Now().Add(time.Hour))
	if beat := fake.reports[len(fake.reports)-1]; beat.Status != manifest.StatusApplying || !reflect.DeepEqual(beat.Services, want) {
		t.Fatalf("beat %+v", beat)
	} else if age := *beat.ServicesAgeMS; age < 90_000 || age > 95_000 {
		t.Fatalf("read %d ms ago", age)
	}
}

// The app a person made may hold the connector the site is reached through: it goes only while Symphony's own is
// connected, by a reading made then.
func TestAHandMadeAppStaysWhileSymphonysConnectorIsNotHealthy(t *testing.T) {
	fake := &symphony{manifest: strings.Replace(siteManifest, `"services":["db"],"joins":[{"service":"db","network":"symphony_edge"}]`, `"services":["db"],"joins":[],"remove":true,"connector":"symphony_edge/web"`, 1)}
	a, host := siteAgent(t, fake)
	went := func() bool {
		return slices.ContainsFunc(host.changes, func(change string) bool {
			return strings.HasPrefix(change, "stop ") || strings.HasPrefix(change, "rm ")
		})
	}
	host.sick = "symphony_edge"
	a.Pass(context.Background())
	last := fake.reports[len(fake.reports)-1]
	if went() || last.Adopted[0].State != manifest.AdoptedFailed || last.Adopted[0].Error != "it stays until Symphony's own connector to Cloudflare is healthy, which is unhealthy" {
		t.Fatalf("%+v\n%s", last.Adopted, strings.Join(host.changes, "\n"))
	}
	host.sick, host.unread = "", "symphony_edge"
	a.Pass(context.Background())
	if last := fake.reports[len(fake.reports)-1]; went() || !strings.Contains(last.Adopted[0].Error, "could not be read: ") || !strings.Contains(last.Adopted[0].Error, "Cannot connect to the Docker daemon") {
		t.Fatalf("%+v\n%s", last.Adopted, strings.Join(host.changes, "\n"))
	}
	host.unread = ""
	a.Pass(context.Background())
	if last := fake.reports[len(fake.reports)-1]; !went() || last.Adopted[0].State != manifest.AdoptedRemoved {
		t.Fatalf("%+v\n%s", last.Adopted, strings.Join(host.changes, "\n"))
	}
}

func TestAProjectThatCanNotBeKeptStopsTheConnectorAndFailsTheDeploy(t *testing.T) {
	fake := &symphony{manifest: siteManifest}
	a, host := siteAgent(t, fake)
	host.joinFails = true
	a.Pass(context.Background())

	for _, change := range host.changes {
		if strings.HasPrefix(change, "compose -p symphony_edge up") || strings.HasPrefix(change, "compose -p site-1 up") {
			t.Fatalf("ran %s", change)
		}
	}
	last := fake.reports[len(fake.reports)-1]
	if last.Status != manifest.StatusFailed || !strings.Contains(last.Error, "data: db on symphony_edge") {
		t.Fatalf("report %+v", last)
	}
	if deploy := last.Deploys[0]; deploy.State != manifest.DeployFailed || !strings.Contains(deploy.Error, "data: db on symphony_edge") {
		t.Fatalf("deploy %+v", deploy)
	}
}

func TestARefusedPullIsToldToSymphonyAndAnUnansweredOneIsTriedAgain(t *testing.T) {
	fake := &symphony{manifest: siteManifest, pullCredential: 503}
	a, _ := siteAgent(t, fake)
	a.Pass(context.Background())
	if deploy := fake.reports[len(fake.reports)-1].Deploys[0]; deploy.State == manifest.DeployFailed {
		t.Fatalf("failed for a Symphony that could not answer: %+v", deploy)
	}

	fake.pullCredential, fake.pulls = 0, nil
	a.PullDigest = func(context.Context, string, sandbox.RegistryCredential) error { return sandbox.ErrPullRefused }
	a.Pass(context.Background())
	deploy := fake.reports[len(fake.reports)-1].Deploys[0]
	if deploy.State != manifest.DeployFailed || !strings.Contains(deploy.Error, "refused the image pull credential") {
		t.Fatalf("deploy %+v", deploy)
	}
	want := []string{"asked for dep_1", `refused {"deploy_id":"dep_1","set_at":"2026-12-08T09:00:00Z"}`}
	if !reflect.DeepEqual(fake.pulls, want) {
		t.Fatalf("pulls %v", fake.pulls)
	}
}

func TestAPullCredentialSymphonyDoesNotHaveFailsTheDeployWithItsWords(t *testing.T) {
	fake := &symphony{manifest: siteManifest, pullCredential: 404}
	a, _ := siteAgent(t, fake)
	a.Pass(context.Background())
	if deploy := fake.reports[len(fake.reports)-1].Deploys[0]; deploy.State != manifest.DeployFailed || !strings.Contains(deploy.Error, "Symphony has no image pull credential.") {
		t.Fatalf("deploy %+v", deploy)
	}
}

func TestTheEnvironmentsMemoryIsTakenOffTheSlotsTheLastOneToo(t *testing.T) {
	a := &Agent{MaxSlots: 4}
	figures := machine.Figures{VCPU: 8, RAMGB: 16}
	whole := a.slots(figures)
	a.reservedMemoryMB.Store(8192)
	if less := a.slots(figures); less >= whole || less < 1 {
		t.Fatalf("%d slots of %d with half the memory kept", less, whole)
	}
	for _, kept := range []int64{12289, 16384, 99999} {
		a.reservedMemoryMB.Store(kept)
		if none := a.slots(figures); none != 0 {
			t.Fatalf("%d slots with %d MB kept", none, kept)
		}
	}
	a.reservedMemoryMB.Store(0)
	a.MaxSlots = 0
	if none := a.slots(figures); none != 0 {
		t.Fatalf("%d slots on a host that takes no run", none)
	}
}

// What Symphony asks over the command stream: a pass at once, the facts of projects and their passwords,
// which are in no log.
func TestTheCommandStreamAsksForAPassAndForReadings(t *testing.T) {
	fake := &symphony{manifest: `{"id":"hmf_1","projects":[]}`, commands: strings.Join([]string{
		`data: {"id":41,"type":"environments.changed"}`,
		`data: {"id":42,"type":"host.read_projects","request_id":"hrd_1","projects":["data"]}`,
		`data: {"id":43,"type":"host.read_passwords","request_id":"hrd_2","project":"data","secrets":{"db":"password"}}`,
		`data: {"id":44,"type":"host.read_passwords","request_id":"hrd_3","project":"data","secrets":{"db":"another"}}`,
		`data: {"id":45,"type":"host.read_projects"}`,
	}, "\n\n") + "\n\n"}
	a, logs := setup(t, fake, &docker{})
	// Only what is asked for makes a second pass.
	a.Interval = time.Hour
	host := &siteHost{secret: filepath.Join(t.TempDir(), "password")}
	if err := os.WriteFile(host.secret, []byte("hand-made-password\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	a.Docker = host.run
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- a.Run(ctx) }()
	defer func() {
		cancel()
		<-done
		if strings.Contains(logs.String(), "hand-made-password") {
			t.Error("the password is in the log")
		}
	}()

	deadline := time.Now().Add(10 * time.Second)
	for {
		fake.mu.Lock()
		passes, readings := 0, len(fake.readings)
		for _, report := range fake.reports {
			if report.Status == manifest.StatusLive {
				passes++
			}
		}
		facts, passwords, refused := fake.readings["hrd_1"], fake.readings["hrd_2"], fake.readings["hrd_3"]
		fake.mu.Unlock()
		if passes >= 2 && readings == 3 {
			if !strings.Contains(facts, `"name":"data-db-1"`) || strings.Contains(facts, "hand-made-password") {
				t.Fatalf("facts %s", facts)
			}
			if passwords != `{"passwords":{"db":"hand-made-password"}}` || refused != `{"error":"db has no file mounted at /run/secrets/another"}` {
				t.Fatalf("passwords %s, refused %s", passwords, refused)
			}
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("%d passes, %d readings", passes, readings)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// A service a move keeps stopped while its site is read-only is no failure of the host.
func TestAServiceAMoveKeepsStoppedIsPaused(t *testing.T) {
	fake := &symphony{manifest: strings.Replace(siteManifest, `"project":{"name":"site-1","services":["web"]`, `"idle":["worker"],"project":{"name":"site-1","services":["web","worker"]`, 1)}
	a, host := siteAgent(t, fake)
	a.applier.Run = func(ctx context.Context, dir string, args ...string) ([]byte, error) {
		command := strings.Join(args, " ")
		if strings.HasPrefix(command, "compose -p data ps") {
			return []byte(`{"Service":"db","State":"running","Health":"healthy"}`), nil
		}
		if strings.HasPrefix(command, "compose -p site-1 ps") {
			return []byte(`{"Service":"web","State":"running","Health":"healthy"}` + "\n" + `{"Service":"worker","State":"exited","ExitCode":0}`), nil
		}
		return host.run(ctx, dir, args...)
	}
	a.deployer.Applier = a.applier
	// The version starts beside the passes; its services are reported once it has.
	var last manifest.Report
	for deadline := time.Now().Add(10 * time.Second); last.Services["site-1/worker"] == "" && time.Now().Before(deadline); time.Sleep(5 * time.Millisecond) {
		a.Pass(context.Background())
		last = fake.reports[len(fake.reports)-1]
	}
	if last.Status != manifest.StatusLive || last.Services["site-1/worker"] != apply.Paused {
		t.Fatalf("%s (%s), services %v", last.Status, last.Error, last.Services)
	}
}

// A site that saves again does before its version is brought up, which starts what was idle; data left behind stops after
// it, and is never taken down.
func TestAPassBringsTheDataOfSitesThatMoveToItsState(t *testing.T) {
	fake := &symphony{manifest: strings.Replace(siteManifest, `"projects":`, `"site_data":[
		{"id":"mov_1","project":"old","services":["postgres"],"state":"stopped"},
		{"id":"mov_2","project":"here","services":["postgres"],"state":"writable"},
		{"id":"mov_3","project":"gone","services":["postgres"],"state":"read_only"}],"projects":`, 1)}
	a, host := siteAgent(t, fake)
	if err := os.MkdirAll(filepath.Join(a.StateDir, "projects", "old"), 0o700); err != nil {
		t.Fatal(err)
	}
	var ran []string
	a.applier.Run = func(ctx context.Context, dir string, args ...string) ([]byte, error) {
		command := strings.Join(args, " ")
		ran = append(ran, command)
		for _, project := range []string{"old", "here"} {
			if strings.HasPrefix(command, "ps --all --no-trunc") && strings.Contains(command, "project="+project+" ") {
				return []byte(project + "1|" + project + "-postgres-1|postgres||running|Up|" + project + "_default|\n"), nil
			}
		}
		if strings.Contains(command, "SELECT count") {
			return []byte("0"), nil
		}
		return host.run(ctx, dir, args...)
	}
	a.deployer.Applier = a.applier
	a.Pass(context.Background())

	at := func(part string) int {
		return slices.IndexFunc(ran, func(command string) bool { return strings.Contains(command, part) })
	}
	saves, up, stops := at("ALTER ROLE app RESET"), at("compose -p site-1 up"), at("stop -t 60 old1")
	if saves < 0 || up < saves || stops < up || at("compose -p old ") >= 0 {
		t.Fatalf("saves %d, up %d, stops %d:\n%s", saves, up, stops, strings.Join(ran, "\n"))
	}
	last := fake.reports[len(fake.reports)-1]
	want := []manifest.SiteDataReport{
		{ID: "mov_2", Project: "here", State: manifest.SiteDataWritable},
		{ID: "mov_1", Project: "old", State: manifest.SiteDataStopped},
		{ID: "mov_3", Project: "gone", State: manifest.SiteDataFailed, Error: "postgres of gone does not run"},
	}
	if !last.MovesSites || !reflect.DeepEqual(last.SiteData, want) {
		t.Fatalf("site data %+v", last.SiteData)
	}
}

func TestACopyIsCarriedBesideTheStreamAndHoldsTheUpdate(t *testing.T) {
	fake := &symphony{manifest: `{"id":"hmf_1","projects":[]}`}
	a, _ := siteAgent(t, fake)
	copying := commands.Command{Type: apply.CopyType, Data: []byte(`{"copy_id":"cpy_1","side":"sends","project":"none","services":["postgres"]}`)}
	if err := a.dataCopier.HoldForUpdate(); err != nil {
		t.Fatal(err)
	}
	if err := a.handleHostCommand(context.Background(), copying); err == nil {
		t.Fatal("a copy started while the agent updates itself")
	}
	a.dataCopier.ReleaseUpdateHold()
	if err := a.handleHostCommand(context.Background(), copying); err != nil {
		t.Fatal(err)
	}
	for deadline := time.Now().Add(10 * time.Second); ; time.Sleep(5 * time.Millisecond) {
		fake.mu.Lock()
		ended := fake.readings["/agent/data_copies/cpy_1/end"]
		fake.mu.Unlock()
		if ended == `{"error":"postgres of none does not run"}` {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("ended %q", ended)
		}
	}
	a.EnvironmentsOff = true
	if err := a.handleHostCommand(context.Background(), copying); err == nil {
		t.Fatal("a host with no environments took a copy")
	}
}
