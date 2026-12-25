package apply

import (
	"context"
	"errors"
	"io"
	"log"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

type fake struct {
	calls   []string
	fail    string
	ps      map[string]string
	fetched []string
	// containers is what docker ps lists of a project: a line each of name|folder.
	containers string
	// restart is each container's restart policy, as docker inspect says it.
	restart map[string]string
	// psErr is docker ps's failure.
	psErr error
	// missing are the images docker image inspect does not find.
	missing []string
}

func (f *fake) run(_ context.Context, dir string, args ...string) ([]byte, error) {
	if args[0] == "ps" {
		return []byte(f.containers), f.psErr
	}
	call := filepath.Base(dir) + ": " + strings.Join(args, " ")
	f.calls = append(f.calls, call)
	if f.fail != "" && strings.Contains(call, f.fail) {
		return []byte("no such image"), errors.New("exit status 1")
	}
	if len(args) > 2 && args[0] == "image" && args[1] == "inspect" && slices.Contains(f.missing, args[len(args)-1]) {
		return []byte("No such image"), errors.New("exit status 1")
	}
	if args[0] == "inspect" {
		return []byte(f.restart[args[len(args)-1]] + "\n"), nil
	}
	if len(args) > 3 && args[3] == "ps" {
		return []byte(f.ps[args[2]]), nil
	}
	return nil, nil
}

func (f *fake) secret(_ context.Context, name string) (string, error) {
	f.fetched = append(f.fetched, name)
	if name == "missing" {
		return "", errors.New("not_found")
	}
	return "value-of-" + name, nil
}

func applier(t *testing.T) (Applier, *fake) {
	f := &fake{}
	return Applier{Root: t.TempDir(), Run: f.run, Secret: f.secret}, f
}

var staging = manifest.Project{
	Name:     "storefront-staging",
	Services: []string{"postgres", "redis"},
	Files:    map[string]string{"compose.yml": `{"name":"storefront-staging"}`},
	Secrets:  []manifest.Secret{{Name: "storefront/staging/POSTGRES_PASSWORD", File: "secrets/postgres_password"}},
}

func TestAProjectIsWrittenWithItsSecretsAndBroughtUp(t *testing.T) {
	a, f := applier(t)
	if err := a.Apply(context.Background(), manifest.Manifest{ID: "hmf_1", Projects: []manifest.Project{staging}}, true); err != nil {
		t.Fatal(err)
	}
	dir := filepath.Join(a.Root, "storefront-staging")
	compose, _ := os.ReadFile(filepath.Join(dir, "compose.yml"))
	if string(compose) != `{"name":"storefront-staging"}` {
		t.Fatalf("compose.yml = %q", compose)
	}
	secret := filepath.Join(dir, "secrets", "postgres_password")
	value, _ := os.ReadFile(secret)
	if string(value) != "value-of-storefront/staging/POSTGRES_PASSWORD" {
		t.Fatalf("secret = %q", value)
	}
	for path, mode := range map[string]os.FileMode{a.Root: 0o700, dir: 0o700, filepath.Dir(secret): 0o700, secret: 0o644} {
		info, _ := os.Stat(path)
		if info.Mode().Perm() != mode {
			t.Errorf("%s mode = %o, want %o", path, info.Mode().Perm(), mode)
		}
	}
	// The first time it reads whether a person has things of that name: none here.
	want := []string{
		`.: network ls --no-trunc --format {{.ID}}|{{.Label "com.docker.compose.project"}} --filter label=com.docker.compose.project=storefront-staging`,
		`.: volume ls --format {{.Name}}|{{.Label "com.docker.compose.project"}} --filter label=com.docker.compose.project=storefront-staging`,
		"storefront-staging: compose -p storefront-staging up -d --remove-orphans",
	}
	if !reflect.DeepEqual(f.calls, want) {
		t.Fatalf("calls = %v", f.calls)
	}

	// A second pass reads a secret again only when told to, or when its file is gone.
	f.fetched = nil
	_ = a.Apply(context.Background(), manifest.Manifest{Projects: []manifest.Project{staging}}, false)
	if len(f.fetched) != 0 {
		t.Fatalf("fetched again: %v", f.fetched)
	}
	_ = os.Remove(secret)
	_ = a.Apply(context.Background(), manifest.Manifest{Projects: []manifest.Project{staging}}, false)
	if len(f.fetched) != 1 {
		t.Fatalf("fetched = %v", f.fetched)
	}

	// Told to (its manifest is another), it writes a value that was set again over the old one, before Compose runs.
	a.Secret = func(context.Context, string) (string, error) { return "another", nil }
	started := ""
	a.Run = func(ctx context.Context, dir string, args ...string) ([]byte, error) {
		if slices.Contains(args, "up") {
			held, _ := os.ReadFile(secret)
			started = string(held)
		}
		return f.run(ctx, dir, args...)
	}
	if err := a.Apply(context.Background(), manifest.Manifest{ID: "hmf_2", Projects: []manifest.Project{staging}}, true); err != nil {
		t.Fatal(err)
	}
	if started != "another" {
		t.Fatalf("Compose ran with %q", started)
	}
}

func TestADroppedProjectIsTakenDownKeepingItsVolumes(t *testing.T) {
	a, f := applier(t)
	_ = a.Apply(context.Background(), manifest.Manifest{Projects: []manifest.Project{staging}}, true)
	f.calls = nil
	if err := a.Apply(context.Background(), manifest.Manifest{}, false); err != nil {
		t.Fatal(err)
	}
	if want := []string{"storefront-staging: compose -p storefront-staging --profile * down --remove-orphans"}; !reflect.DeepEqual(f.calls, want) {
		t.Fatalf("calls = %v", f.calls)
	}
	if projects, _ := a.Projects(); len(projects) != 0 {
		t.Fatalf("projects = %v", projects)
	}
}

func TestADroppedServiceLeavesNoSecretBehind(t *testing.T) {
	a, _ := applier(t)
	both := staging
	both.Secrets = append([]manifest.Secret{{Name: "storefront/staging/REDIS_PASSWORD", File: "secrets/redis_password"}}, staging.Secrets...)
	if err := a.Apply(context.Background(), manifest.Manifest{Projects: []manifest.Project{both}}, true); err != nil {
		t.Fatal(err)
	}
	dir := filepath.Join(a.Root, "storefront-staging")
	if _, err := os.Stat(filepath.Join(dir, "secrets", "redis_password")); err != nil {
		t.Fatal(err)
	}

	if err := a.Apply(context.Background(), manifest.Manifest{Projects: []manifest.Project{staging}}, false); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(dir, "secrets", "redis_password")); !os.IsNotExist(err) {
		t.Fatalf("redis_password still there: %v", err)
	}
	for _, kept := range []string{"compose.yml", "secrets/postgres_password"} {
		if _, err := os.Stat(filepath.Join(dir, kept)); err != nil {
			t.Errorf("%s: %v", kept, err)
		}
	}
}

func TestAFailureNamesItsProject(t *testing.T) {
	a, f := applier(t)
	f.fail = "up -d"
	err := a.Apply(context.Background(), manifest.Manifest{Projects: []manifest.Project{staging}}, true)
	if err == nil || !strings.Contains(err.Error(), "storefront-staging: docker compose up: exit status 1: no such image") {
		t.Fatalf("err = %v", err)
	}

	missing := staging
	missing.Secrets = []manifest.Secret{{Name: "missing", File: "secrets/x"}}
	err = a.Apply(context.Background(), manifest.Manifest{Projects: []manifest.Project{missing}}, true)
	if err == nil || !strings.Contains(err.Error(), "secret missing: not_found") {
		t.Fatalf("err = %v", err)
	}
}

// A project that fails is named, and the others are brought up and the dropped ones taken down all the same; a deploy
// waits only on the failure of its own data.
func TestAProjectThatFailsKeepsNoOtherFromComingUp(t *testing.T) {
	a, f := applier(t)
	f.fail = "shop-production-maintenance: compose -p shop-production-maintenance up"
	page := manifest.Project{Name: "shop-production-maintenance", Services: []string{"maintenance"}, Files: map[string]string{"compose.yml": "{}"}}
	if err := os.MkdirAll(filepath.Join(a.Root, "dropped"), 0o700); err != nil {
		t.Fatal(err)
	}
	err := a.Apply(context.Background(), manifest.Manifest{Projects: []manifest.Project{page, staging}}, true)
	var failed *ProjectsError
	if !errors.As(err, &failed) || len(failed.Failed) != 1 || !strings.Contains(err.Error(), "shop-production-maintenance: docker compose up: exit status 1: no such image") {
		t.Fatalf("err = %v", err)
	}
	for _, call := range []string{"storefront-staging: compose -p storefront-staging up -d --remove-orphans", "dropped: compose -p dropped --profile * down --remove-orphans"} {
		if !slices.Contains(f.calls, call) {
			t.Errorf("%q was not run: %v", call, f.calls)
		}
	}
	if blocking := BlockingDeploy(err, "storefront-staging"); blocking != nil {
		t.Errorf("the staging data's deploy waits on %v", blocking)
	}
	if blocking := BlockingDeploy(err, "shop-production-maintenance"); blocking == nil {
		t.Error("a deploy whose data failed does not wait")
	}
	if blocking := BlockingDeploy(errors.New("no networks"), "storefront-staging"); blocking == nil {
		t.Error("a failure of the whole host does not hold deploys")
	}
	if BlockingDeploy(nil, "x") != nil {
		t.Error("nothing failed")
	}
}

// The images a manifest asks for ahead are pulled when absent, each failure named.
func TestImagesAheadArePulledWhenAbsent(t *testing.T) {
	a, f := applier(t)
	f.fail = "pull nginx:refused"
	f.missing = []string{"nginx:absent", "nginx:refused"}
	err := a.PullAhead(context.Background(), []string{"nginx:present", "nginx:absent", "nginx:refused"})
	if err == nil || err.Error() != "nginx:refused could not be pulled: exit status 1: no such image" {
		t.Fatalf("err = %v", err)
	}
	if !slices.Contains(f.calls, ".: pull nginx:absent") || slices.Contains(f.calls, ".: pull nginx:present") {
		t.Fatalf("calls = %v", f.calls)
	}
}

func TestNamesThatLeaveTheRootAreRefused(t *testing.T) {
	a, _ := applier(t)
	for _, project := range []manifest.Project{
		{Name: "../etc"},
		{Name: "p", Files: map[string]string{"../../etc/passwd": "x"}},
		{Name: "p", Files: map[string]string{"/etc/passwd": "x"}},
		{Name: "p", Secrets: []manifest.Secret{{Name: "s", File: "../s"}}},
	} {
		if err := a.Apply(context.Background(), manifest.Manifest{Projects: []manifest.Project{project}}, true); err == nil {
			t.Errorf("%+v was applied", project)
		}
	}
}

func TestHealthReadsBothShapesOfComposePs(t *testing.T) {
	a, f := applier(t)
	f.ps = map[string]string{
		"lines": `{"Service":"postgres","State":"running","Health":"healthy"}
{"Service":"redis","State":"running","Health":"starting"}
`,
		"array": `[{"Service":"web","State":"running","Health":""},{"Service":"db","State":"exited","Health":""},{"Service":"cache","State":"running","Health":"unhealthy"}]`,
		"empty": "",
	}
	states, err := a.Health(context.Background(), map[string][]string{
		"lines": {"postgres", "redis"}, "array": {"web", "db", "cache"}, "empty": {"api"},
	})
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]string{
		"lines/postgres": Healthy, "lines/redis": Starting,
		"array/web": Running, "array/db": Stopped, "array/cache": Unhealthy,
		"empty/api": Missing,
	}
	if !reflect.DeepEqual(states, want) {
		t.Fatalf("states = %v", states)
	}

	// A one-shot that ended with 0 is finished: one the manifest does not name, declared not to start again.
	f.ps["deploy"] = `{"ID":"c1","Service":"migrate","State":"exited","ExitCode":0}
{"ID":"c2","Service":"broken","State":"exited","ExitCode":3}
{"ID":"c3","Service":"dropped","State":"exited","ExitCode":0}
{"ID":"c4","Service":"web","State":"exited","ExitCode":0}
{"ID":"c5","Service":"unborn","State":"created","ExitCode":0}
`
	f.restart = map[string]string{"c1": "no", "c2": "no", "c3": "unless-stopped", "c4": "no", "c5": "no"}
	states, err = a.Health(context.Background(), map[string][]string{"deploy": {"web"}})
	want = map[string]string{
		"deploy/migrate": Finished, "deploy/broken": Stopped, "deploy/dropped": Stopped, "deploy/web": Stopped, "deploy/unborn": Stopped,
	}
	if err != nil || !reflect.DeepEqual(states, want) {
		t.Fatalf("states = %v, %v", states, err)
	}
	f.fail = "inspect"
	if states, err = a.Health(context.Background(), map[string][]string{"deploy": {"web"}}); err == nil || states["deploy/migrate"] != Stopped {
		t.Fatalf("a restart policy that can't be read: %v, %v", states, err)
	}
	f.fail = ""

	// One project that can't be read hides no other.
	f.ps["bad"] = "{not json"
	states, err = a.Health(context.Background(), map[string][]string{"bad": {"x"}, "empty": {"api"}})
	if err == nil || !reflect.DeepEqual(states, map[string]string{"empty/api": Missing}) {
		t.Fatalf("bad output parsed: %v, %v", states, err)
	}
	f.fail = "ps"
	if _, err := a.Health(context.Background(), map[string][]string{"lines": {"x"}}); err == nil {
		t.Fatal("failed ps answered")
	}
}

// Compose knows a project by its name alone: containers someone started by hand under it stay, and no
// project is brought up over them.
func TestContainersTheAgentDidNotStartStay(t *testing.T) {
	a, f := applier(t)
	if err := a.Apply(context.Background(), manifest.Manifest{Projects: []manifest.Project{staging}}, true); err != nil {
		t.Fatal(err)
	}
	own := "own-redis-1|" + filepath.Join(a.Root, "storefront-staging") + "\n"
	f.calls, f.containers = nil, own+"by-hand-site-1|/opt/site\nplain|\n"
	err := a.Apply(context.Background(), manifest.Manifest{Projects: []manifest.Project{staging}}, false)
	if err == nil || !strings.Contains(err.Error(), "are kept: by-hand-site-1, plain") || len(f.calls) != 0 {
		t.Fatalf("err = %v, calls = %v", err, f.calls)
	}
	if err := a.Apply(context.Background(), manifest.Manifest{}, false); err != nil {
		t.Fatal(err)
	}
	if want := []string{"storefront-staging: rm -f own-redis-1"}; !reflect.DeepEqual(f.calls, want) {
		t.Fatalf("calls = %v", f.calls)
	}

	// With its own containers only, Compose does both.
	f.calls, f.containers = nil, own
	_ = a.Apply(context.Background(), manifest.Manifest{Projects: []manifest.Project{staging}}, true)
	_ = a.Apply(context.Background(), manifest.Manifest{}, false)
	if len(f.calls) != 2 || !strings.Contains(f.calls[0], "up -d") || !strings.Contains(f.calls[1], "down") {
		t.Fatalf("calls = %v", f.calls)
	}
}

// While docker can't say whose containers a project's name has, nothing is started over them nor removed.
func TestContainersThatCantBeListedStay(t *testing.T) {
	a, f := applier(t)
	if err := a.Apply(context.Background(), manifest.Manifest{Projects: []manifest.Project{staging}}, true); err != nil {
		t.Fatal(err)
	}
	f.calls, f.containers, f.psErr = nil, "Cannot connect to the Docker daemon", errors.New("exit status 1")
	for name, wanted := range map[string]manifest.Manifest{"up": {Projects: []manifest.Project{staging}}, "down": {}} {
		if err := a.Apply(context.Background(), wanted, true); err == nil || !strings.Contains(err.Error(), "docker ps: exit status 1: Cannot connect") {
			t.Fatalf("%s: err = %v", name, err)
		}
	}
	if _, err := os.Stat(filepath.Join(a.Root, "storefront-staging")); len(f.calls) != 0 || err != nil {
		t.Fatalf("calls = %v, folder %v", f.calls, err)
	}
}

// What a failed restore printed reaches Symphony's state and the app: the lines Postgres puts a row's values in stay
// on the host, and the error itself is told.
func TestAFailedProgramTellsNoRowValues(t *testing.T) {
	said := `pg_restore: error: could not execute query: ERROR:  duplicate key value violates unique constraint "users_email_key"
DETAIL:  Key (email)=(someone@example.com) already exists.
CONTEXT:  COPY users, line 3: "3	someone@example.com	Someone"
COPY users, line 4: "4	other@example.com	Other"
Command was: COPY public.users (id, email, name) FROM stdin;
pg_restore: detail: Key (id)=(3) already exists.
pg_restore: hint: the row 3 someone@example.com
LINE 1: SELECT 'someone@example.com'
               ^
pg_restore: warning: errors ignored on restore: 1`
	told := toldOf(said)
	// A message's detail or context may go on over several lines: they all stay.
	if strings.Contains(told, "someone@example.com") || strings.Contains(told, "other@example.com") || strings.Contains(told, "Key (id)") {
		t.Fatalf("a row's values are told: %q", told)
	}
	for _, kept := range []string{`duplicate key value violates unique constraint "users_email_key"`, "errors ignored on restore: 1"} {
		if !strings.Contains(told, kept) {
			t.Fatalf("%q is not told: %q", kept, told)
		}
	}
	if long := toldOf(strings.Repeat("x", 3*maxSaid)); len(long) != maxSaid {
		t.Fatalf("%d bytes told, not the last %d", len(long), maxSaid)
	}
}

// A site a move holds has every service idle: each that runs is stopped and none is started, and its data says it takes
// no write only once none of them runs.
func TestADeployHeldWholeStopsEveryServiceAndStartsNone(t *testing.T) {
	a, f := applier(t)
	ctx := context.Background()
	deployer := &Deployer{Applier: a, Dir: t.TempDir(), Log: log.New(io.Discard, "", 0)}
	deploy := manifest.Deploy{
		ID: "dep_live", State: manifest.DeployStarted, Data: "shop-production", Idle: []string{"site-x", "api-x"},
		Project: manifest.Project{Name: "shop-production-x", Services: []string{"site-x", "api-x"}, Files: map[string]string{"compose.yml": "{}"}},
	}
	f.containers = "c1|shop-production-x-site-x-1|site-x|/w|running|Up|symphony_edge|False\nc2|shop-production-x-api-x-1|api-x|/w|running|Up|default|False\n"
	data := []manifest.SiteData{{ID: "mov_1", Project: "shop-production", Services: []string{"postgres"}, State: manifest.SiteDataReadOnly}}
	if reports := a.SiteData(ctx, data, []manifest.Deploy{deploy}); reports[0].State != manifest.SiteDataFailed || reports[0].Error != "site-x, api-x still runs" {
		t.Fatalf("reports = %+v", reports)
	}
	if err := deployer.keepUp(ctx, deploy); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(f.calls, []string{".: stop -t 30 c1", ".: stop -t 30 c2"}) {
		t.Fatalf("calls = %v", f.calls)
	}
	if len(Awake(deploy)) != 0 {
		t.Fatalf("awake = %v", Awake(deploy))
	}
}

// An error line itself can quote a value it refused: the value is left out, the error's shape and the names it
// quotes (a table, a constraint) told.
func TestAFailedProgramsErrorLeavesOutTheValuesItQuotes(t *testing.T) {
	for said, told := range map[string]string{
		`pg_restore: error: COPY failed for table "users": ERROR:  invalid input syntax for type integer: "someone@example.com"`: `pg_restore: error: COPY failed for table "users": ERROR:  invalid input syntax for type integer: "…"`,
		`ERROR:  value "99999999999" is out of range for type integer`:                                                           `ERROR:  value "…" is out of range for type integer`,
		`ERROR:  invalid input value for enum mood: 'very happy'`:                                                                `ERROR:  invalid input value for enum mood: '…'`,
		`ERROR:  duplicate key value violates unique constraint "users_email_key"`:                                               `ERROR:  duplicate key value violates unique constraint "users_email_key"`,
		`ERROR:  null value in column "email" of relation "users" violates not-null constraint`:                                  `ERROR:  null value in column "email" of relation "users" violates not-null constraint`,
	} {
		if got := toldOf(said); got != told {
			t.Errorf("toldOf(%q) = %q, not %q", said, got, told)
		}
	}
}

// Enforced read-only data swaps the site's account for one that only reads, resumes wherever an agent stopped, and
// gives the account back before the data takes writes again.
func TestEnforcedReadOnlyDataSwapsTheSitesAccount(t *testing.T) {
	for _, step := range []struct {
		name, roles, state string
		enforced           bool
		want               []string
		not                string
	}{
		{"first", "", manifest.SiteDataReadOnly, true, []string{"-U app -d postgres -tAc CREATE ROLE symphony_switch", "-U symphony_switch -d postgres -tAc DO", "pg_terminate_backend"}, ""},
		{"stopped before the swap", "symphony_switch", manifest.SiteDataReadOnly, true, []string{"-U symphony_switch -d postgres -tAc DO"}, "CREATE ROLE symphony_switch"},
		{"swapped", "symphony_owner\nsymphony_switch", manifest.SiteDataReadOnly, true, []string{"pg_terminate_backend"}, "RENAME"},
		{"not enforced", "", manifest.SiteDataReadOnly, false, nil, "symphony_switch"},
		{"given back", "symphony_owner\nsymphony_switch", manifest.SiteDataWritable, false, []string{"-U symphony_switch -d postgres -tAc DROP ROLE IF EXISTS symphony_reader; ALTER ROLE app RENAME TO symphony_reader; ALTER ROLE symphony_owner RENAME TO app", "-U app -d postgres -tAc DROP ROLE symphony_switch", "RESET default_transaction_read_only", "state_change < clock_timestamp() - interval '1 second'", "SELECT count(*) FROM pg_stat_activity", "DROP ROLE IF EXISTS symphony_reader"}, "usename IS NULL"},
		{"stopped before the end", "symphony_switch", manifest.SiteDataWritable, false, []string{"-U app -d postgres -tAc DROP ROLE symphony_switch", "DROP ROLE IF EXISTS symphony_reader"}, "RENAME"},
		{"never swapped", "", manifest.SiteDataWritable, false, []string{"RESET default_transaction_read_only"}, "symphony_switch SUPERUSER"},
	} {
		t.Run(step.name, func(t *testing.T) {
			a, f := applier(t)
			f.containers = "c1|shop-production-postgres-1|postgres|/w|running|Up|default|False\n"
			run := a.Run
			a.Run = func(ctx context.Context, dir string, args ...string) ([]byte, error) {
				output, err := run(ctx, dir, args...)
				switch statement := args[len(args)-1]; {
				case strings.HasPrefix(statement, "SELECT rolname FROM pg_roles"):
					return []byte(step.roles + "\n"), nil
				case strings.HasPrefix(statement, "SELECT count(*) FROM pg_stat_activity"):
					return []byte("0\n"), nil
				}
				return output, err
			}
			data := []manifest.SiteData{{ID: "mov_1", Project: "shop-production", Services: []string{"postgres"}, State: step.state, Enforced: step.enforced}}
			if reports := a.SiteData(context.Background(), data, nil); reports[0].State != step.state || reports[0].Enforced != step.enforced {
				t.Fatalf("reports = %+v", reports)
			}
			calls := strings.Join(f.calls, "\n")
			rest := calls
			for _, want := range step.want {
				_, after, found := strings.Cut(rest, want)
				if !found {
					t.Fatalf("%q is not next in:\n%s", want, calls)
				}
				rest = after
			}
			if step.not != "" && strings.Contains(strings.ReplaceAll(calls, "rolname IN ('symphony_owner', 'symphony_switch')", ""), step.not) {
				t.Fatalf("%q was run:\n%s", step.not, calls)
			}
		})
	}
}
