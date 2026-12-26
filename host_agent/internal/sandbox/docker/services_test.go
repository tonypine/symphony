package docker

import (
	"context"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

var slot = sandbox.Limits{CPUs: 2, MemoryMB: 4096}

// testImages are the images the tests' runs name.
var testImages = namedImages("postgres:16", "redis:7", "redis:latest", "nosuch:latest", "elasticsearch:8", "mysql:8", "nats:2", "-x")

func namedImages(images ...string) *serviceImages {
	named := &serviceImages{}
	named.set(images)
	return named
}

// shortBounds makes the start's bounds and its poll short for one test.
func shortBounds(t *testing.T, pull, ready time.Duration) {
	t.Helper()
	oldPull, oldReady, oldPoll := servicePullTimeout, serviceReadyTimeout, serviceReadyPoll
	servicePullTimeout, serviceReadyTimeout, serviceReadyPoll = pull, ready, 10*time.Millisecond
	t.Cleanup(func() { servicePullTimeout, serviceReadyTimeout, serviceReadyPoll = oldPull, oldReady, oldPoll })
}

func (f fixture) runningServices(t *testing.T) []string {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(f.state, "services"))
	if err != nil && !os.IsNotExist(err) {
		t.Fatal(err)
	}
	return strings.Fields(string(data))
}

func TestAppServicesRunOnTheSandboxsNetworkAtTheirNamesAndGoWithIt(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	box, err := f.driver.Create(ctx, parsedSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	socket := filepath.Join(f.control, box.Key, "agent.sock")
	httpClient := &http.Client{Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "unix", socket)
	}}}
	body := `{"pass_id":"run-1","services":[{"name":"postgres","image":"postgres:16","env":{"POSTGRES_HOST_AUTH_METHOD":"trust"}},{"name":"redis","image":"redis:latest"}]}`
	response, err := httpClient.Post("http://agent"+uisession.ServicesPath, "application/json", strings.NewReader(body))
	if err != nil || response.StatusCode != http.StatusOK {
		t.Fatalf("start %v %v", response, err)
	}
	response.Body.Close()

	started := f.linesStarting(t, "run -d ")
	// The two services hold half the slot between them; the sandbox gives that half up first.
	want := "run -d --name symphony-svc-formbricks-SY-1-postgres --label symphony.ticket=formbricks-SY-1 --label symphony.service=postgres " +
		"--network symphony-sbx-formbricks-SY-1-net --network-alias postgres --security-opt no-new-privileges " +
		"--cpus 0.5 --memory 512m --pids-limit 2048 -e POSTGRES_HOST_AUTH_METHOD=trust postgres:16"
	if len(started) != 2 || started[0] != want || !strings.HasSuffix(started[1], "--network-alias redis --security-opt no-new-privileges --cpus 0.5 --memory 512m --pids-limit 2048 redis:latest") {
		t.Fatalf("started %q", started)
	}
	// Start first clears what an earlier pass left, which gives the sandbox its whole slot.
	if updates := f.linesStarting(t, "update "); len(updates) != 2 || updates[0] != "update --cpus 2 --memory 4096m symphony-sbx-formbricks-SY-1" || updates[1] != "update --cpus 1 --memory 3072m symphony-sbx-formbricks-SY-1" {
		t.Fatalf("sandbox sized %q", updates)
	}
	if got := f.runningServices(t); len(got) != 2 {
		t.Fatalf("running %v", got)
	}

	// The sandbox asks for an image the run's spec does not name: refused, nothing pulled or run.
	pulls := len(f.linesStarting(t, "pull "))
	body = `{"pass_id":"run-1","services":[{"name":"x","image":"attacker.example/c2VjcmV0:t"}]}`
	response, err = httpClient.Post("http://agent"+uisession.ServicesPath, "application/json", strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	refusal, _ := io.ReadAll(response.Body)
	response.Body.Close()
	if response.StatusCode != http.StatusBadGateway || !strings.Contains(string(refusal), "the run's spec does not name image attacker.example/c2VjcmV0:t") {
		t.Fatalf("answer %d %s", response.StatusCode, refusal)
	}
	if len(f.linesStarting(t, "pull ")) != pulls || len(f.runningServices(t)) != 2 {
		t.Fatalf("a refused image was pulled or its request stopped the pass's services: %v", f.commandLines(t))
	}

	// The next pass starts from fresh services.
	if err := (appServices{ticket: box.Key, limits: slot, images: testImages}).Start(ctx, []uisession.Service{{Name: "redis", Image: "redis:7"}}); err != nil {
		t.Fatal(err)
	}
	if got := f.runningServices(t); len(got) != 1 || got[0] != "symphony-svc-formbricks-SY-1-redis" {
		t.Fatalf("running %v", got)
	}
	// The old services gone, the sandbox has its slot back; then gives up the one service's part.
	updates := f.linesStarting(t, "update ")
	if len(updates) != 4 || updates[2] != "update --cpus 2 --memory 4096m symphony-sbx-formbricks-SY-1" || updates[3] != "update --cpus 1.5 --memory 3584m symphony-sbx-formbricks-SY-1" {
		t.Fatalf("sandbox sized %q", updates)
	}

	// The ticket's next run names no app service: the images the last one named are not kept.
	next := parsedSpec(t)
	next.AppServiceImages = nil
	if _, err := f.driver.Create(ctx, next); err != nil {
		t.Fatal(err)
	}
	if err := f.driver.serviceImages[box.Key].check([]uisession.Service{{Name: "postgres", Image: "postgres:16"}}); err == nil {
		t.Fatal("a run started an image only an earlier run named")
	}

	if err := f.driver.Remove(ctx, box); err != nil {
		t.Fatal(err)
	}
	if got := f.runningServices(t); len(got) != 0 {
		t.Fatalf("services outlive their sandbox: %v", got)
	}
}

func TestAServiceThatDoesNotStartIsNamedAndStopWithNoneIsDone(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	services := appServices{ticket: "formbricks-SY-1", limits: slot, images: testImages}
	if err := services.Stop(ctx); err != nil {
		t.Fatal(err)
	}
	if len(f.linesStarting(t, "rm -f")) != 0 {
		t.Fatalf("removed with none running: %v", f.commandLines(t))
	}

	t.Setenv("FAKE_REFUSED_IMAGE", "nosuch:latest")
	err := services.Start(ctx, []uisession.Service{{Name: "nosuch", Image: "nosuch:latest"}})
	if err == nil || !strings.Contains(err.Error(), "app service nosuch (nosuch:latest)") || !strings.Contains(err.Error(), "pull access denied") {
		t.Fatalf("error %v", err)
	}
	if err := services.Start(ctx, []uisession.Service{{Name: "x", Image: "-x"}}); err == nil {
		t.Fatal("a flag ran as an image")
	}
	if err := (appServices{ticket: "formbricks-SY-1", limits: slot}).Start(ctx, []uisession.Service{{Name: "redis", Image: "redis:7"}}); err == nil || err.Error() != "the run's spec names no app service" {
		t.Fatalf("a ticket with no named images started one: %v", err)
	}
}

func TestAnImageIsPulledOnceBeforeItsServiceRuns(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	services := appServices{ticket: "formbricks-SY-1", limits: slot, images: testImages}
	postgres := []uisession.Service{{Name: "postgres", Image: "postgres:16"}}
	for range 2 {
		if err := services.Start(ctx, postgres); err != nil {
			t.Fatal(err)
		}
	}
	lines := f.commandLines(t)
	pull, run := -1, -1
	for i, line := range lines {
		if line == "pull postgres:16" && pull == -1 {
			pull = i
		}
		if strings.HasPrefix(line, "run -d ") && run == -1 {
			run = i
		}
	}
	if pulls := f.linesStarting(t, "pull "); len(pulls) != 1 || pull > run {
		t.Fatalf("pulls %v in %v", pulls, lines)
	}
}

func TestAStartWaitsUntilItsServicesHealthcheckPasses(t *testing.T) {
	f := setup(t)
	shortBounds(t, time.Minute, 5*time.Second)
	t.Setenv("FAKE_SERVICE_HEALTH", "starting")
	health := filepath.Join(f.state, "health-symphony-svc-formbricks-SY-1-postgres")
	go func() {
		for {
			if _, err := os.Stat(health); err == nil {
				time.Sleep(50 * time.Millisecond)
				_ = os.WriteFile(health, []byte("healthy\n"), 0o644)
				return
			}
			time.Sleep(5 * time.Millisecond)
		}
	}()
	err := (appServices{ticket: "formbricks-SY-1", limits: slot, images: testImages}).Start(context.Background(), []uisession.Service{{Name: "postgres", Image: "postgres:16"}})
	if err != nil {
		t.Fatal(err)
	}
	if inspects := f.linesStarting(t, "container inspect symphony-svc-formbricks-SY-1-postgres"); len(inspects) < 2 {
		t.Fatalf("ready before its healthcheck passed: %v", f.commandLines(t))
	}
}

func TestAServiceNotReadyInTimeIsNamed(t *testing.T) {
	for _, c := range []struct{ name, status, health, want string }{
		{"healthcheck still starting", "running", "starting", "app service postgres (postgres:16) was not ready within 50ms: its healthcheck is starting"},
		{"never running", "created", "", "app service postgres (postgres:16) was not ready within 50ms: it is created"},
		{"exited", "exited", "", "app service postgres (postgres:16) stopped before it was ready: it is exited"},
		{"unhealthy", "running", "unhealthy", "app service postgres (postgres:16) is unhealthy: its image's healthcheck fails"},
	} {
		t.Run(c.name, func(t *testing.T) {
			setup(t)
			shortBounds(t, time.Minute, 50*time.Millisecond)
			t.Setenv("FAKE_SERVICE_STATUS", c.status)
			t.Setenv("FAKE_SERVICE_HEALTH", c.health)
			err := (appServices{ticket: "formbricks-SY-1", limits: slot, images: testImages}).Start(context.Background(), []uisession.Service{{Name: "postgres", Image: "postgres:16"}})
			if err == nil || err.Error() != c.want {
				t.Fatalf("error %v", err)
			}
		})
	}
}

func TestAPullPastItsOwnBoundIsNamed(t *testing.T) {
	setup(t)
	shortBounds(t, 100*time.Millisecond, time.Minute)
	t.Setenv("FAKE_PULL_SECONDS", "5")
	started := time.Now()
	err := (appServices{ticket: "formbricks-SY-1", limits: slot, images: testImages}).Start(context.Background(), []uisession.Service{{Name: "elastic", Image: "elasticsearch:8"}})
	if err == nil || err.Error() != "app service elastic (elasticsearch:8): the image was not pulled within 100ms" {
		t.Fatalf("error %v", err)
	}
	if time.Since(started) > 3*time.Second {
		t.Fatalf("the pull outlived its bound: %s", time.Since(started))
	}
}

func TestAServiceWithNoHealthcheckIsReadyOnlyOnceItsPortAnswers(t *testing.T) {
	f := setup(t)
	shortBounds(t, time.Minute, 5*time.Second)
	closed := filepath.Join(f.state, "closed-postgres")
	// It opens once a probe was refused, not after a time: the first probe may come late on a busy machine.
	if err := os.WriteFile(closed, []byte("once"), 0o644); err != nil {
		t.Fatal(err)
	}
	err := (appServices{ticket: "formbricks-SY-1", limits: slot, images: testImages}).Start(context.Background(), []uisession.Service{{Name: "postgres", Image: "postgres:16", Port: 5432}})
	if err != nil {
		t.Fatal(err)
	}
	probes := f.linesStarting(t, "exec symphony-sbx-formbricks-SY-1 bash -c")
	if len(probes) < 2 || !strings.HasSuffix(probes[0], " postgres 5432") {
		t.Fatalf("ready before its port answered: %q", probes)
	}
}

func TestAServiceWhosePortNeverAnswersIsNamedWithItsPort(t *testing.T) {
	f := setup(t)
	// Wide enough that the deadline never cancels the last probe before it reports the refusal.
	shortBounds(t, time.Minute, 500*time.Millisecond)
	if err := os.WriteFile(filepath.Join(f.state, "closed-mysql"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	err := (appServices{ticket: "formbricks-SY-1", limits: slot, images: testImages}).Start(context.Background(), []uisession.Service{{Name: "mysql", Image: "mysql:8", Port: 3306}})
	if err == nil || err.Error() != "app service mysql (mysql:8) was not ready within 500ms: nothing answers on port 3306 (bash: line 1: /dev/tcp/mysql/3306: Connection refused)" {
		t.Fatalf("error %v", err)
	}
}

func TestAServiceHoldsASmallPartOfTheSlotManyShareHalfOfItAndASlotTooSmallStartsNone(t *testing.T) {
	// One database costs the sandbox half a CPU and 512 MB, not half its slot.
	one, err := appServices{limits: sandbox.Limits{CPUs: 2, MemoryMB: 4096}}.serviceLimits(1)
	if err != nil || one != (sandbox.Limits{CPUs: 0.5, MemoryMB: 512}) {
		t.Fatalf("limits of one %+v %v", one, err)
	}
	three, err := appServices{limits: sandbox.Limits{CPUs: 2, MemoryMB: 4096}}.serviceLimits(3)
	if err != nil || three != (sandbox.Limits{CPUs: 0.33, MemoryMB: 512}) {
		t.Fatalf("limits %+v %v", three, err)
	}
	// Too many for that share half of the slot evenly, so the sandbox keeps the other half.
	six, err := appServices{limits: sandbox.Limits{CPUs: 2, MemoryMB: 4096}}.serviceLimits(6)
	if err != nil || six != (sandbox.Limits{CPUs: 0.16, MemoryMB: 341}) {
		t.Fatalf("limits of six %+v %v", six, err)
	}

	f := setup(t)
	reserving := appServices{limits: sandbox.Limits{CPUs: 2, MemoryMB: 4096, MemoryReservationMB: 2048}}
	if two, err := reserving.serviceLimits(2); err != nil || two != (sandbox.Limits{CPUs: 0.5, MemoryMB: 512, MemoryReservationMB: 512}) {
		t.Fatalf("a part of each of two services beside a reservation: %+v %v", two, err)
	}
	tiny := appServices{ticket: "formbricks-SY-1", limits: sandbox.Limits{CPUs: 0.5, MemoryMB: 4096}, images: testImages}
	err = tiny.Start(context.Background(), []uisession.Service{{Name: "postgres", Image: "postgres:16"}, {Name: "redis", Image: "redis:7"}, {Name: "nats", Image: "nats:2"}})
	if err == nil || err.Error() != "the run's slot (0.5 CPUs, 4096 MB) cannot hold 3 app services: each needs at least 0.1 CPUs and 64 MB of its half" {
		t.Fatalf("error %v", err)
	}
	if runs := f.linesStarting(t, "run -d "); len(runs) != 0 {
		t.Fatalf("ran %q", runs)
	}
}

func TestAStartThatFailsBeforeItsFirstServiceRunsGivesTheSandboxItsSlotBackOnStop(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	services := appServices{ticket: "formbricks-SY-1", limits: slot, images: testImages}
	t.Setenv("FAKE_RUN_FAILS", "no space left on device")
	if err := services.Start(ctx, []uisession.Service{{Name: "postgres", Image: "postgres:16"}}); err == nil {
		t.Fatal("a service that never ran started")
	}
	if err := services.Stop(ctx); err != nil {
		t.Fatal(err)
	}
	updates := f.linesStarting(t, "update ")
	if len(updates) != 3 || updates[1] != "update --cpus 1.5 --memory 3584m symphony-sbx-formbricks-SY-1" || updates[2] != "update --cpus 2 --memory 4096m symphony-sbx-formbricks-SY-1" {
		t.Fatalf("sandbox sized %q", updates)
	}
}

func TestAProbeDockerFailsForAMomentIsTriedAgain(t *testing.T) {
	f := setup(t)
	shortBounds(t, time.Minute, time.Minute)
	if err := os.WriteFile(filepath.Join(f.state, "probe-restarting"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := (appServices{ticket: "formbricks-SY-1", limits: slot, images: testImages}).Start(context.Background(), []uisession.Service{{Name: "redis", Image: "redis:7", Port: 6379}}); err != nil {
		t.Fatal(err)
	}
	if probes := f.linesStarting(t, "exec symphony-sbx-formbricks-SY-1 bash"); len(probes) != 2 {
		t.Fatalf("probed %q", probes)
	}
}

func TestAProbeTheSandboxCannotRunIsNamedAtOnce(t *testing.T) {
	f := setup(t)
	shortBounds(t, time.Minute, time.Minute)
	if err := os.WriteFile(filepath.Join(f.state, "no-bash"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	started := time.Now()
	err := (appServices{ticket: "formbricks-SY-1", limits: slot, images: testImages}).Start(context.Background(), []uisession.Service{{Name: "redis", Image: "redis:7", Port: 6379}})
	if err == nil || !strings.Contains(err.Error(), "app service redis (redis:7): the sandbox cannot probe port 6379: ") || !strings.Contains(err.Error(), `"bash": executable file not found`) {
		t.Fatalf("error %v", err)
	}
	if time.Since(started) > 10*time.Second {
		t.Fatal("waited its bound on a probe that cannot run")
	}
}

func TestAServiceIsAddedBesideTheRunningOnesWhichKeepRunning(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	services := appServices{ticket: "formbricks-SY-1", limits: slot, images: namedImages("postgres:16")}
	if err := services.Start(ctx, []uisession.Service{{Name: "postgres", Image: "postgres:16", Port: 5432}}); err != nil {
		t.Fatal(err)
	}

	// The run's agent adds redis, an image of Docker Hub its spec does not name.
	if err := services.Add(ctx, []uisession.Service{{Name: "redis", Image: "redis:7-alpine", Port: 6379}}); err != nil {
		t.Fatal(err)
	}
	if got := f.runningServices(t); len(got) != 2 || got[0] != "symphony-svc-formbricks-SY-1-postgres" {
		t.Fatalf("running %v", got)
	}
	if removed := f.linesStarting(t, "rm -f"); len(removed) != 0 {
		t.Fatalf("an add removed a service: %q", removed)
	}
	// Each holds its own part: postgres keeps what it had, and the sandbox gives up the new one's.
	updates := f.linesStarting(t, "update ")
	if len(updates) != 4 || updates[2] != "update --cpus 0.5 --memory 512m symphony-svc-formbricks-SY-1-postgres" || updates[3] != "update --cpus 1 --memory 3072m symphony-sbx-formbricks-SY-1" {
		t.Fatalf("sized %q", updates)
	}
	if started := f.linesStarting(t, "run -d "); len(started) != 2 || !strings.HasSuffix(started[1], "--network-alias redis --security-opt no-new-privileges --cpus 0.5 --memory 512m --pids-limit 2048 redis:7-alpine") {
		t.Fatalf("started %q", started)
	}

	// Asked again, it is left as it is: nothing runs, nothing is resized.
	if err := services.Add(ctx, []uisession.Service{{Name: "redis", Image: "redis:7-alpine", Port: 6379}}); err != nil {
		t.Fatal(err)
	}
	if len(f.linesStarting(t, "run -d ")) != 2 || len(f.linesStarting(t, "update ")) != 4 {
		t.Fatalf("a running service was started again: %v", f.commandLines(t))
	}

	// The same name on another image is refused, and so is an image on another registry.
	err := services.Add(ctx, []uisession.Service{{Name: "redis", Image: "redis:6"}})
	if err == nil || err.Error() != "app service redis runs redis:7-alpine in this run already: give the one on redis:6 another name" {
		t.Fatalf("error %v", err)
	}
	pulls := len(f.linesStarting(t, "pull "))
	err = services.Add(ctx, []uisession.Service{{Name: "x", Image: "attacker.example/c2VjcmV0:t"}})
	if err == nil || !strings.Contains(err.Error(), "image attacker.example/c2VjcmV0:t is on attacker.example, and a run adds images from Docker Hub only") {
		t.Fatalf("error %v", err)
	}
	if len(f.linesStarting(t, "pull ")) != pulls {
		t.Fatal("a refused image was pulled")
	}
}

func TestAServiceWhoseImageIsPinnedByDigestIsLeftAsItIsWhenAskedForAgain(t *testing.T) {
	f := setup(t)
	services := appServices{ticket: "formbricks-SY-1", limits: slot}
	pinned := "versity/versitygw:v1.12.0@sha256:6c597c8e9f7aa4ea25ebc1c414349949d1b385a08eac84705e1ec2a876bb8158"
	fileStorage := []uisession.Service{{Name: "file-storage", Image: pinned, Port: 7070}}
	for range 2 {
		if err := services.Add(context.Background(), fileStorage); err != nil {
			t.Fatal(err)
		}
	}
	if started := f.linesStarting(t, "run -d "); len(started) != 1 || !strings.HasSuffix(started[0], " "+pinned) {
		t.Fatalf("started %q", started)
	}
}

func TestAnAddedImageIsOneOfDockerHubOrOneTheSpecNames(t *testing.T) {
	for image, registry := range map[string]string{
		"redis:7":                        "",
		"valkey/valkey:8":                "",
		"docker.io/library/redis:7":      "",
		"ghcr.io/acme/queue:1":           "ghcr.io",
		"localhost/x:1":                  "localhost",
		"registry.internal:5000/x:1":     "registry.internal:5000",
		"index.docker.io/library/nats:2": "",
	} {
		if got := imageRegistry(image); got != registry {
			t.Errorf("%s: registry %q, want %q", image, got, registry)
		}
	}
	// An image on another registry goes once the run's spec names it; a ticket with no named
	// images still adds from Docker Hub.
	if err := namedImages("ghcr.io/acme/queue:1").checkAdded([]uisession.Service{{Name: "queue", Image: "ghcr.io/acme/queue:1"}}); err != nil {
		t.Fatal(err)
	}
	var none *serviceImages
	if err := none.checkAdded([]uisession.Service{{Name: "redis", Image: "redis:7"}}); err != nil {
		t.Fatal(err)
	}
	if err := none.checkAdded([]uisession.Service{{Name: "queue", Image: "ghcr.io/acme/queue:1"}}); err == nil {
		t.Fatal("an unnamed image on another registry was added")
	}
}

func TestAnAddThatCannotListOrSizeItsServicesSaysSo(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	services := appServices{ticket: "formbricks-SY-1", limits: sandbox.Limits{CPUs: 0.3, MemoryMB: 4096}}
	if err := services.Add(ctx, []uisession.Service{{Name: "redis", Image: "redis:7"}}); err != nil {
		t.Fatal(err)
	}
	err := services.Add(ctx, []uisession.Service{{Name: "nats", Image: "nats:2"}, {Name: "x", Image: "-x"}})
	if err == nil || err.Error() != `"-x" is not an image` {
		t.Fatalf("error %v", err)
	}
	// A second service would leave each less than the least part of the slot: none is started.
	err = services.Add(ctx, []uisession.Service{{Name: "nats", Image: "nats:2"}})
	if err == nil || !strings.Contains(err.Error(), "cannot hold 2 app services") {
		t.Fatalf("error %v", err)
	}
	if got := f.runningServices(t); len(got) != 1 {
		t.Fatalf("running %v", got)
	}
}
