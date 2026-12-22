//go:build !windows

package apply

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os/exec"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// These run a real postgres and a real Redis on the machine's own Docker: what a copy rests on is what they do with a
// dump, a setting and a restart.

// relay is Symphony between the two sides of a copy. lose has the piece of that number never come to be sent, after
// which the sender is said to have failed.
type relay struct {
	mu      sync.Mutex
	pieces  map[int64]channel.CopyPiece
	results []channel.CopyResult
	lose    int64
	alter   func(*channel.CopyPiece)
	gone    bool
}

func (r *relay) SendCopyPiece(_ context.Context, _ string, piece channel.CopyPiece) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.lose != 0 && piece.Number >= r.lose {
		return &channel.RefusedError{Status: http.StatusConflict, Code: "copy_failed", Message: "the copy was given up"}
	}
	piece.Data = append([]byte(nil), piece.Data...)
	if r.alter != nil {
		r.alter(&piece)
	}
	r.pieces[piece.Number] = piece
	return nil
}

func (r *relay) CopyPiece(ctx context.Context, _ string, number int64) (*channel.CopyPiece, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if piece, there := r.pieces[number]; there {
		return &piece, nil
	}
	if r.lose != 0 && number >= r.lose {
		return nil, &channel.RefusedError{Status: http.StatusConflict, Code: "copy_failed", Message: "the copy was given up"}
	}
	return nil, pause(ctx, 10*time.Millisecond)
}

func (r *relay) KeepCopy(context.Context, string) error {
	if r.gone {
		return &channel.RefusedError{Status: http.StatusNotFound, Code: "not_found", Message: "Symphony carries no such copy"}
	}
	return nil
}

func (r *relay) EndCopy(_ context.Context, _ string, result channel.CopyResult) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.results = append(r.results, result)
	return nil
}

// dataHost is a host with the data project of a site, as Symphony renders one.
func (h *deployHost) dataProject(t *testing.T, name string) string {
	t.Helper()
	project := h.prefix + "-" + name
	compose, _ := json.Marshal(map[string]any{
		"name": project,
		"services": map[string]any{
			"postgres": map[string]any{
				"image": "postgres:17-alpine", "restart": "unless-stopped", "secrets": []string{"postgres_password"},
				"environment": map[string]string{"POSTGRES_USER": "app", "POSTGRES_DB": "app", "POSTGRES_PASSWORD_FILE": "/run/secrets/postgres_password"},
				"entrypoint":  []string{"sh", "-c", "docker-ensure-initdb.sh postgres && exec env -u POSTGRES_PASSWORD_FILE docker-entrypoint.sh postgres"},
				"volumes":     []string{"postgres_data:/var/lib/postgresql/data"},
				"healthcheck": map[string]any{"test": []string{"CMD-SHELL", "pg_isready -h 127.0.0.1 -U app -d app"}, "interval": "1s", "retries": 30},
			},
			"redis": map[string]any{
				"image": "redis:7-alpine", "restart": "unless-stopped", "secrets": []string{"redis_password"},
				"entrypoint":  []string{"sh", "-c", "exec docker-entrypoint.sh redis-server - <<CONFIG\nappendonly yes\nrequirepass \"$$(cat /run/secrets/redis_password)\"\nCONFIG\n"},
				"volumes":     []string{"redis_data:/data"},
				"healthcheck": map[string]any{"test": []string{"CMD-SHELL", `printf 'AUTH %s\nPING\n' "$$(cat /run/secrets/redis_password)" | redis-cli | grep -q PONG`}, "interval": "1s", "retries": 30},
			},
		},
		"volumes": map[string]any{"postgres_data": map[string]any{}, "redis_data": map[string]any{}},
		"secrets": map[string]any{"postgres_password": map[string]any{"file": "./secrets/postgres_password"}, "redis_password": map[string]any{"file": "./secrets/redis_password"}},
	})
	data := manifest.Project{Name: project, Services: []string{"postgres", "redis"}, Files: map[string]string{"compose.yml": string(compose)},
		Secrets: []manifest.Secret{{Name: "r/production/POSTGRES_PASSWORD", File: "secrets/postgres_password"}, {Name: "r/production/REDIS_PASSWORD", File: "secrets/redis_password"}}}
	if err := h.Applier.write(context.Background(), data, true); err != nil {
		t.Fatal(err)
	}
	if err := h.Applier.compose(context.Background(), project, "up", "-d", "--wait"); err != nil {
		t.Fatal(err)
	}
	return project
}

func newDataHost(t *testing.T) *deployHost {
	t.Helper()
	host := newDeployHost(t)
	for _, image := range []string{"postgres:17-alpine", "redis:7-alpine"} {
		if exec.Command("docker", "image", "inspect", image).Run() != nil {
			if output, err := exec.Command("docker", "pull", "-q", image).CombinedOutput(); err != nil {
				t.Skipf("no %s: %s", image, output)
			}
		}
	}
	return host
}

func (h *deployHost) container(t *testing.T, project, service string) string {
	t.Helper()
	container, err := h.Applier.containerOf(context.Background(), project, service)
	if err != nil || container.id == "" {
		t.Fatalf("%s/%s: %v", project, service, err)
	}
	return container.id
}

// save runs a statement as the app does, under the settings of its role, and answers what went wrong.
func (h *deployHost) save(t *testing.T, project, statement string) error {
	t.Helper()
	output, err := exec.Command("docker", "exec", h.container(t, project, "postgres"), "psql", "-X", "-q", "-v", "ON_ERROR_STOP=1", "-U", "app", "-d", "app", "-tAc", statement).CombinedOutput()
	if err != nil {
		return errors.New(strings.TrimSpace(string(output)))
	}
	return nil
}

func (h *deployHost) redis(t *testing.T, project, command string) string {
	t.Helper()
	said, err := h.Applier.redis(context.Background(), h.container(t, project, "redis"), command)
	if err != nil {
		t.Fatal(err)
	}
	return said
}

func (h *deployHost) read(t *testing.T, project, statement string) string {
	t.Helper()
	said, err := h.Applier.sql(context.Background(), h.container(t, project, "postgres"), "app", statement)
	if err != nil {
		t.Fatal(err)
	}
	return said
}

func (h *deployHost) fill(t *testing.T, project string) {
	t.Helper()
	if err := h.save(t, project, `CREATE TABLE notes (id serial PRIMARY KEY, note text); INSERT INTO notes (note) SELECT repeat(md5(n::text), 40) FROM generate_series(1, 20000) n;
		CREATE SCHEMA other; CREATE TABLE other."Odd name" (a int); CREATE INDEX ON notes (md5(note)); CREATE VIEW seen AS SELECT id FROM notes`); err != nil {
		t.Fatal(err)
	}
	h.redis(t, project, "set kept yes")
	h.redis(t, project, "set passing yes ex 3000")
	h.redis(t, project, "-n 3 rpush queue a b c")
}

func (h *deployHost) site(id, project, state string) []manifest.SiteData {
	return []manifest.SiteData{{ID: id, Project: project, Services: []string{"postgres", "redis"}, State: state}}
}

func (h *deployHost) settled(t *testing.T, id, project, state string) {
	t.Helper()
	want := []manifest.SiteDataReport{{ID: id, Project: project, State: state}}
	if reports := h.Applier.SiteData(context.Background(), h.site(id, project, state), nil); !reflect.DeepEqual(reports, want) {
		t.Fatalf("reports = %+v", reports)
	}
}

// copyBetween carries a copy from one project to the other and answers what the sender and the receiver said of it.
func (h *deployHost) copyBetween(t *testing.T, id, from, to string, way *relay) (sent, received channel.CopyResult) {
	t.Helper()
	results := map[string]channel.CopyResult{}
	var both sync.WaitGroup
	var mu sync.Mutex
	for side, project := range map[string]string{copySends: from, copyReceives: to} {
		copier := &DataCopier{Applier: h.Applier, Symphony: way, Stream: DockerStream, Alone: func(do func() error) error { return do() }, Log: log.New(io.Discard, "", 0)}
		both.Add(1)
		go func() {
			defer both.Done()
			asked := copyRequest{CopyID: id, Side: side, Project: project, Services: []string{"postgres", "redis"}}
			carry := copier.send
			if side == copyReceives {
				carry = copier.receive
			}
			services, err := carry(context.Background(), asked)
			result := channel.CopyResult{Services: services}
			if err != nil {
				result.Error = err.Error()
			}
			mu.Lock()
			results[side] = result
			mu.Unlock()
		}()
	}
	both.Wait()
	return results[copySends], results[copyReceives]
}

func newRelay() *relay { return &relay{pieces: map[int64]channel.CopyPiece{}} }

func TestASitesDataIsCopiedWhole(t *testing.T) {
	h := newDataHost(t)
	from, to := h.dataProject(t, "from"), h.dataProject(t, "to")
	h.fill(t, from)
	h.settled(t, "mov_1", from, manifest.SiteDataReadOnly)
	h.settled(t, "mov_1", to, manifest.SiteDataReadOnly)

	sent, received := h.copyBetween(t, "cpy_1", from, to, newRelay())
	if sent.Error != "" || received.Error != "" {
		t.Fatalf("sent %+v, received %+v", sent, received)
	}
	if !reflect.DeepEqual(sent, received) {
		t.Fatalf("sent %+v, received %+v", sent, received)
	}
	if counts := sent.Services["postgres"].Counts; counts["public.notes"] != 20000 || len(counts) != 2 {
		t.Fatalf("counts = %v", counts)
	}
	if counts := sent.Services["redis"].Counts; !reflect.DeepEqual(counts, map[string]int64{"db0": 1, "db3": 1}) {
		t.Fatalf("counts = %v", counts)
	}
	facts, err := h.Applier.ReadProjects(context.Background(), []string{from})
	if err != nil {
		t.Fatal(err)
	}
	h.Applier.PutDataSizes(context.Background(), facts)
	for _, container := range facts[0].Containers {
		if container.DataBytes == nil || *container.DataBytes < 4096 {
			t.Fatalf("%s holds %v bytes", container.Service, container.DataBytes)
		}
	}
	if held := h.Applier.DataBytes(context.Background())[from]; held != *facts[0].Containers[0].DataBytes+*facts[0].Containers[1].DataBytes {
		t.Fatalf("%s holds %d bytes", from, held)
	}
	// The copy is read as it was, and takes no write yet.
	if at := h.read(t, to, "SELECT nextval('notes_id_seq')"); at != "20001" {
		t.Fatalf("the next id is %s", at)
	}
	if err := h.save(t, to, "INSERT INTO notes (note) VALUES ('x')"); err == nil || !strings.Contains(err.Error(), "read-only") {
		t.Fatalf("the copy took a write: %v", err)
	}
	if said := h.redis(t, to, "set x y"); !strings.HasPrefix(said, "NOREPLICAS") {
		t.Fatalf("the copy's Redis took a write: %s", said)
	}
	if ttl := h.redis(t, to, "ttl passing"); ttl == "-1" || ttl == "-2" {
		t.Fatalf("a key that expires has ttl %s", ttl)
	}
	// Copied again, as after Symphony's restart.
	if sent, received = h.copyBetween(t, "cpy_2", from, to, newRelay()); received.Error != "" || !reflect.DeepEqual(sent, received) {
		t.Fatalf("again: sent %+v, received %+v", sent, received)
	}

	h.settled(t, "mov_1", to, manifest.SiteDataWritable)
	if err := h.save(t, to, "INSERT INTO notes (note) VALUES ('after')"); err != nil {
		t.Fatal(err)
	}
	if said := h.redis(t, to, "set x y"); said != "OK" {
		t.Fatalf("redis: %s", said)
	}
	// What came survives a restart, and is the site's own from now on.
	if output, err := exec.Command("docker", "restart", h.container(t, to, "redis")).CombinedOutput(); err != nil {
		t.Fatal(string(output))
	}
	for deadline := time.Now().Add(time.Minute); ; time.Sleep(50 * time.Millisecond) {
		said, err := h.Applier.redis(context.Background(), h.container(t, to, "redis"), "ping")
		if err == nil && said == "PONG" {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("redis does not answer: %q, %v", said, err)
		}
	}
	if said := h.redis(t, to, "-n 3 lrange queue 0 -1"); said != "a\nb\nc" {
		t.Fatalf("the queue is %q", said)
	}
	if _, received = h.copyBetween(t, "cpy_3", from, to, newRelay()); !strings.Contains(received.Error, "already holds 2 tables") {
		t.Fatalf("copied over a site's data: %+v", received)
	}

	h.settled(t, "mov_1", from, manifest.SiteDataStopped)
	if postgres, err := h.Applier.containerOf(context.Background(), from, "postgres"); err != nil || postgres.state != "exited" {
		t.Fatalf("postgres = %+v, %v", postgres, err)
	}
	// What another site runs in is never removed; what this one left is, once a person says so.
	if reports := h.Applier.SiteData(context.Background(), h.site("mov_1", to, manifest.SiteDataRemoved), nil); reports[0].State != manifest.SiteDataFailed || !strings.Contains(reports[0].Error, "so its data is kept") {
		t.Fatalf("reports = %+v", reports)
	}
	h.settled(t, "mov_1", from, manifest.SiteDataRemoved)
	h.settled(t, "mov_1", from, manifest.SiteDataRemoved)
	if volumes, err := h.Applier.labelled(context.Background(), "volume", from); err != nil || len(volumes) != 0 || len(h.containersOf(t, from)) != 0 {
		t.Fatalf("left: %v, %v", volumes, err)
	}
	if volumes, err := h.Applier.labelled(context.Background(), "volume", to); err != nil || len(volumes) != 2 {
		t.Fatalf("volumes of the site: %v, %v", volumes, err)
	}
}

// A dump cut in the middle leaves the target without a table and the source as it was.
func TestACopyCutShortLeavesNothingBehind(t *testing.T) {
	h := newDataHost(t)
	from, to := h.dataProject(t, "from"), h.dataProject(t, "to")
	h.fill(t, from)
	before := h.read(t, from, "SELECT count(*) FROM notes")
	for name, way := range map[string]*relay{
		"cut": {pieces: map[int64]channel.CopyPiece{}, lose: 2},
		"altered": {pieces: map[int64]channel.CopyPiece{}, alter: func(piece *channel.CopyPiece) {
			if piece.End {
				piece.SHA256 = "another"
			}
		}},
	} {
		_, received := h.copyBetween(t, "cpy_"+name, from, to, way)
		if received.Error == "" {
			t.Fatalf("%s: %+v", name, received)
		}
		if tables := h.read(t, to, "SELECT count(*) "+tablesOfTheSite); tables != "0" {
			t.Fatalf("%s: the target has %s tables", name, tables)
		}
		if databases := h.read(t, to, "SELECT count(*) FROM pg_database WHERE datname = 'app_incoming'"); databases != "0" {
			t.Fatalf("%s: what came is left", name)
		}
	}
	if after := h.read(t, from, "SELECT count(*) FROM notes"); after != before {
		t.Fatalf("the source has %s rows, and had %s", after, before)
	}
	if err := h.save(t, from, "INSERT INTO notes (note) VALUES ('still')"); err != nil {
		t.Fatal(err)
	}
}

// What a site has open when its writes stop is not left able to write, and what it opened meanwhile is not left unable to.
func TestConnectionsFollowTheSitesWrites(t *testing.T) {
	h := newDataHost(t)
	project := h.dataProject(t, "from")
	if err := h.save(t, project, "CREATE TABLE notes (note text)"); err != nil {
		t.Fatal(err)
	}
	// await returns once the session printed line.
	session := func() (input io.WriteCloser, await func(line string), end func() string) {
		command := exec.Command("docker", "exec", "-i", h.container(t, project, "postgres"), "psql", "-X", "-q", "-U", "app", "-d", "app", "-tA")
		input, _ = command.StdinPipe()
		said := &saidSoFar{}
		command.Stdout, command.Stderr = said, said
		if err := command.Start(); err != nil {
			t.Fatal(err)
		}
		await = func(line string) {
			t.Helper()
			for deadline := time.Now().Add(time.Minute); !strings.Contains(said.String(), line+"\n"); time.Sleep(10 * time.Millisecond) {
				if time.Now().After(deadline) {
					t.Fatalf("the session did not print %q: %q", line, said.String())
				}
			}
		}
		fmt.Fprintln(input, "SELECT 'connected';")
		await("connected")
		return input, await, func() string { _ = input.Close(); _ = command.Wait(); return said.String() }
	}
	input, _, ended := session()
	h.settled(t, "mov_1", project, manifest.SiteDataReadOnly)
	fmt.Fprintln(input, "INSERT INTO notes VALUES ('late');")
	if said := ended(); h.read(t, project, "SELECT count(*) FROM notes") != "0" {
		t.Fatalf("a connection from before wrote: %s", said)
	}
	input, await, ended := session()
	// The next pass ends no connection.
	h.settled(t, "mov_1", project, manifest.SiteDataReadOnly)
	fmt.Fprintln(input, "SELECT 'read';")
	await("read")
	h.settled(t, "mov_1", project, manifest.SiteDataWritable)
	if said := ended(); !strings.Contains(said, "read") {
		t.Fatalf("a read was cut: %s", said)
	}
	if err := h.save(t, project, "INSERT INTO notes VALUES ('again')"); err != nil {
		t.Fatal(err)
	}
}

// Read-only data that is enforced takes no write from the site's account, whatever it asks for, with its own password
// still, and is the site's own again once it is writable.
func TestEnforcedReadOnlyDataTakesNoWriteOfTheSite(t *testing.T) {
	h := newDataHost(t)
	project := h.dataProject(t, "enforced")
	h.fill(t, project)
	data := h.site("mov_1", project, manifest.SiteDataReadOnly)
	data[0].Enforced = true
	for range 2 {
		if reports := h.Applier.SiteData(context.Background(), data, nil); reports[0].State != manifest.SiteDataReadOnly || !reports[0].Enforced {
			t.Fatalf("reports = %+v", reports)
		}
	}
	for _, write := range []string{
		"BEGIN READ WRITE; INSERT INTO notes (note) VALUES ('x'); COMMIT",
		"BEGIN READ WRITE; CREATE TABLE late (a int); COMMIT",
		"BEGIN READ WRITE; ALTER ROLE app SUPERUSER; COMMIT",
		"SET ROLE symphony_owner",
	} {
		if err := h.save(t, project, write); err == nil || !strings.Contains(err.Error(), "permission denied") {
			t.Errorf("%s: %v", write, err)
		}
	}
	login := exec.Command("docker", "exec", h.container(t, project, "postgres"), "sh", "-c",
		`PGPASSWORD="$(cat /run/secrets/postgres_password)" psql -h "$(hostname -i | cut -d' ' -f1)" -U app -d app -tAc 'SELECT count(*) FROM notes'`)
	if output, err := login.CombinedOutput(); err != nil || strings.TrimSpace(string(output)) != "20000" {
		t.Fatalf("the site can't read with its password: %v: %s", err, output)
	}
	h.settled(t, "mov_1", project, manifest.SiteDataWritable)
	h.settled(t, "mov_1", project, manifest.SiteDataWritable)
	if err := h.save(t, project, "INSERT INTO notes (note) VALUES ('x'); ALTER TABLE notes ADD COLUMN more int"); err != nil {
		t.Fatal(err)
	}
	if roles := h.read(t, project, "SELECT count(*) FROM pg_roles WHERE rolname LIKE 'symphony%'"); roles != "0" {
		t.Fatalf("%s roles of Symphony's are left", roles)
	}
}

// The services no visitor waits for stop before the site stops saving, and run again once it saves.
func TestIdleServicesStopBeforeTheWritesDo(t *testing.T) {
	h := newDeployHost(t)
	ctx := context.Background()
	deploy := h.deploy("live", ready, "true")
	compose := strings.Replace(deploy.Project.Files["compose.yml"], `"web":{`, `"worker":{"image":"`+testImage+`","init":true,"command":["sh","-c","sleep 600"]},"web":{`, 1)
	deploy.Project.Files["compose.yml"], deploy.Project.Services = compose, []string{"web", "worker"}
	deploy.State, deploy.Data = manifest.DeployStarted, "the-data"
	state := func(service string) string {
		container, err := h.Applier.containerOf(ctx, deploy.Project.Name, service)
		if err != nil {
			t.Fatal(err)
		}
		return container.state
	}
	converge := func() {
		t.Helper()
		if err := h.Converge(ctx, []manifest.Deploy{deploy}, true, nil); err != nil {
			t.Fatal(err)
		}
	}
	converge()
	if state("worker") != "running" {
		t.Fatal("the worker does not run")
	}
	deploy.Idle = []string{"worker"}
	data := []manifest.SiteData{{ID: "mov_1", Project: "the-data", State: manifest.SiteDataReadOnly}}
	if reports := h.Applier.SiteData(ctx, data, []manifest.Deploy{deploy}); reports[0].State != manifest.SiteDataFailed || reports[0].Error != "worker still runs" {
		t.Fatalf("reports = %+v", reports)
	}
	converge()
	if state("worker") != "exited" || state("web") != "running" {
		t.Fatalf("worker is %s, web %s", state("worker"), state("web"))
	}
	if reports := h.Applier.SiteData(ctx, data, []manifest.Deploy{deploy}); reports[0].State != manifest.SiteDataReadOnly {
		t.Fatalf("reports = %+v", reports)
	}
	deploy.Idle = nil
	converge()
	if state("worker") != "running" {
		t.Fatal("the worker did not start again")
	}
}

// A held deploy has its images and its data, and starts nothing of it until Symphony says so; its idle service not then
// either.
func TestAHeldDeployStartsNothing(t *testing.T) {
	h := newDeployHost(t)
	ctx := context.Background()
	deploy := h.deploy("next", ready, "true")
	deploy.Hold = true
	for range 2 {
		if err := h.Converge(ctx, []manifest.Deploy{deploy}, true, nil); err != nil {
			t.Fatal(err)
		}
	}
	report := h.report("next")
	if names := h.stepNames("next"); report.State != manifest.DeployRunning || !reflect.DeepEqual(names, []string{"pull done", "data done"}) {
		t.Fatalf("report = %+v, steps %v", report, names)
	}
	if left, err := h.Applier.listed(ctx, deploy.Project.Name); err != nil || len(left) != 0 {
		t.Fatalf("containers = %v, %v", left, err)
	}
	deploy.Hold = false
	if err := h.Converge(ctx, []manifest.Deploy{deploy}, false, nil); err != nil || h.report("next").State != manifest.DeployStarted {
		t.Fatalf("report = %+v, %v", h.report("next"), err)
	}
}

func TestACopyIsStartedOnceAndHeldForNoUpdate(t *testing.T) {
	way := newRelay()
	release := make(chan struct{})
	run := func(ctx context.Context, _ string, _ ...string) ([]byte, error) {
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-release:
			return nil, errors.New("no docker")
		}
	}
	copier := &DataCopier{Applier: Applier{Run: run}, Symphony: way, Log: log.New(io.Discard, "", 0)}
	command := func(id string) commands.Command {
		return commands.Command{Type: CopyType, Data: json.RawMessage(`{"copy_id":"` + id + `","side":"sends","project":"r-production","services":["postgres"]}`)}
	}
	if err := copier.Start(context.Background(), commands.Command{Type: CopyType, Data: json.RawMessage(`{"copy_id":"a","side":"both"}`)}); err == nil {
		t.Fatal("a copy with no side was taken")
	}
	for _, id := range []string{"cpy_1", "cpy_1", "cpy_2"} {
		if err := copier.Start(context.Background(), command(id)); err != nil {
			t.Fatal(err)
		}
	}
	if err := copier.HoldForUpdate(); err == nil {
		t.Fatal("an update would end the copy")
	}
	close(release)
	for deadline := time.Now().Add(10 * time.Second); copier.HoldForUpdate() != nil; time.Sleep(10 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("the copy does not end")
		}
	}
	if len(way.results) != 2 || way.results[1].Error != "docker ps: no docker:" {
		t.Fatalf("results = %+v", way.results)
	}
	if err := copier.Start(context.Background(), command("cpy_3")); err == nil {
		t.Fatal("a copy started while the agent updates itself")
	}
	copier.ReleaseUpdateHold()
	if err := copier.Start(context.Background(), command("cpy_3")); err != nil {
		t.Fatal(err)
	}
}

// A copy Symphony no longer carries, as after its restart, ends by itself.
func TestACopySymphonyForgotIsGivenUp(t *testing.T) {
	way := newRelay()
	way.gone = true
	run := func(ctx context.Context, _ string, _ ...string) ([]byte, error) {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	copier := &DataCopier{Applier: Applier{Run: run}, Symphony: way, Log: log.New(io.Discard, "", 0), AliveEvery: time.Millisecond}
	copier.run(context.Background(), copyRequest{CopyID: "cpy_1", Side: copySends, Project: "r-production", Services: []string{"postgres"}})
	if len(way.results) != 1 || way.results[0].Error != "Symphony carries no such copy" {
		t.Fatalf("results = %+v", way.results)
	}
}

// saidSoFar keeps what a command prints, read while it runs.
type saidSoFar struct {
	mu   sync.Mutex
	text strings.Builder
}

func (s *saidSoFar) Write(text []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.text.Write(text)
}

func (s *saidSoFar) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.text.String()
}
