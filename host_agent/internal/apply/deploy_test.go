//go:build !windows

package apply

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// These run the machine's own Docker: what a deploy rests on (a health check awaited, a migration found
// again, a network joined) is Compose's, not the agent's. They need an image with a shell.
const testImage = "alpine:3"

type deployHost struct {
	*Deployer
	prefix  string
	pulled  []string
	pullErr error
	runs    []string
	mu      sync.Mutex // guards runs
}

func newDeployHost(t *testing.T) *deployHost {
	t.Helper()
	if exec.Command("docker", "version").Run() != nil {
		t.Skip("no Docker daemon answers")
	}
	if exec.Command("docker", "image", "inspect", testImage).Run() != nil {
		if output, err := exec.Command("docker", "pull", "-q", testImage).CombinedOutput(); err != nil {
			t.Skipf("no %s: %s", testImage, output)
		}
	}
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	host := &deployHost{prefix: fmt.Sprintf("symphony-test-%d", time.Now().UnixNano())}
	run := func(ctx context.Context, dir string, args ...string) ([]byte, error) {
		host.mu.Lock()
		host.runs = append(host.runs, strings.Join(args, " "))
		host.mu.Unlock()
		return Docker(ctx, dir, args...)
	}
	host.Deployer = &Deployer{
		Applier: Applier{Root: filepath.Join(root, "projects"), Run: run, Secret: func(_ context.Context, name string) (string, error) {
			return "postgres://app:hunter2@db:5432/app", nil
		}},
		Dir: filepath.Join(root, "deploys"), Log: log.New(io.Discard, "", 0),
		Pull: func(_ context.Context, deployID, image string) error {
			host.pulled = append(host.pulled, deployID+" "+image)
			return host.pullErr
		},
		DataWithin: 20 * time.Second, MigrateWithin: 20 * time.Second, StartWithin: 20 * time.Second,
	}
	t.Cleanup(func() {
		for kind, args := range map[string][]string{"container": {"rm", "-f", "-v"}, "volume": {"rm"}, "network": {"rm"}} {
			list := []string{kind, "ls", "-q"}
			if kind == "container" {
				list = append(list, "-a")
			}
			ids, _ := exec.Command("docker", append(list, "--filter", "name="+host.prefix)...).Output()
			if names := strings.Fields(string(ids)); len(names) > 0 && kind == "container" {
				_ = exec.Command("docker", append(append([]string{kind}, args...), names...)...).Run()
			}
		}
		for _, kind := range []string{"volume", "network"} {
			ids, _ := exec.Command("docker", kind, "ls", "-q", "--filter", "name="+host.prefix).Output()
			for _, id := range strings.Fields(string(ids)) {
				_ = exec.Command("docker", kind, "rm", id).Run()
			}
		}
	})
	return host
}

// deploy is an app of one service running command beside a migration.
func (h *deployHost) deploy(id, command, migration string) manifest.Deploy {
	service := func(script string, more map[string]any) map[string]any {
		made := map[string]any{"image": testImage, "command": []string{"sh", "-c", script}, "init": true, "secrets": []string{"database_url"}}
		for key, value := range more {
			made[key] = value
		}
		return made
	}
	compose, _ := json.Marshal(map[string]any{
		"name": h.prefix + "-" + id,
		"services": map[string]any{
			"web":     service(command, map[string]any{"healthcheck": map[string]any{"test": []string{"CMD-SHELL", "echo checked; test -e /tmp/ready"}, "interval": "1s", "retries": 2}}),
			"migrate": service(migration, map[string]any{"profiles": []string{"migrate"}, "restart": "no", "volumes": []string{"ran:/ran"}}),
		},
		"volumes": map[string]any{"ran": map[string]any{}},
		"secrets": map[string]any{"database_url": map[string]any{"file": "./secrets/database_url"}},
	})
	return manifest.Deploy{
		ID: id, State: manifest.DeployRunning, Images: []string{testImage}, Migration: "migrate",
		Project: manifest.Project{
			Name: h.prefix + "-" + id, Services: []string{"web"}, Files: map[string]string{"compose.yml": string(compose)},
			Secrets: []manifest.Secret{{Name: "r/production/DATABASE_URL", File: "secrets/database_url"}},
		},
	}
}

const ready = "touch /tmp/ready; sleep 600"

func (h *deployHost) stepNames(id string) (names []string) {
	for _, step := range h.report(id).Steps {
		names = append(names, step.Name+" "+step.State)
	}
	return names
}

func (h *deployHost) containersOf(t *testing.T, project string) []listedContainer {
	t.Helper()
	containers, err := h.Applier.listed(context.Background(), project)
	if err != nil {
		t.Fatal(err)
	}
	return containers
}

func TestADeployMigratesOnceThenStartsHealthyAndIsTakenAwayWhenDropped(t *testing.T) {
	h := newDeployHost(t)
	ctx := context.Background()
	deploy := h.deploy("one", ready, "echo x >> /ran/times; wc -l < /ran/times; cat /run/secrets/database_url")
	if err := h.Converge(ctx, []manifest.Deploy{deploy}, true, nil); err != nil {
		t.Fatal(err)
	}
	report := h.Reported()[0]
	if report.State != manifest.DeployStarted || report.Error != "" {
		t.Fatalf("report %+v", report)
	}
	if want := []string{"pull done", "data done", "migrate done", "start done"}; !reflect.DeepEqual(h.stepNames("one"), want) {
		t.Fatalf("steps %v", h.stepNames("one"))
	}
	if report.MigrationOutput != "1\n…" {
		t.Fatalf("migration output %q", report.MigrationOutput)
	}
	health, err := h.Applier.Health(ctx, map[string][]string{deploy.Project.Name: deploy.Project.Services})
	if want := map[string]string{deploy.Project.Name + "/web": Healthy, deploy.Project.Name + "/migrate": Finished}; err != nil || !reflect.DeepEqual(health, want) {
		t.Fatalf("health %v, %v", health, err)
	}

	// Another agent on the same folder goes on from there: nothing runs twice.
	again := &Deployer{Applier: h.Applier, Dir: h.Dir, Log: h.Log, Pull: h.Pull}
	before := h.containersOf(t, deploy.Project.Name)
	if err := again.Converge(ctx, []manifest.Deploy{deploy}, false, nil); err != nil {
		t.Fatal(err)
	}
	after := h.containersOf(t, deploy.Project.Name)
	for i := range before {
		if before[i].id != after[i].id {
			t.Fatalf("a container was made anew: %v, then %v", before, after)
		}
	}
	if len(h.pulled) != 0 {
		t.Fatalf("pulled an image the host has: %v", h.pulled)
	}

	// Dropped from the manifest: its containers go, the migration's too, and what was kept of it.
	if err := h.Applier.Apply(ctx, manifest.Manifest{}, false); err != nil {
		t.Fatal(err)
	}
	if err := h.Converge(ctx, nil, false, nil); err != nil {
		t.Fatal(err)
	}
	if left := h.containersOf(t, deploy.Project.Name); len(left) != 0 || len(h.Reported()) != 0 {
		t.Fatalf("left %v, %v", left, h.Reported())
	}
}

func TestAFailedStepTakesAwayOnlyWhatTheDeployStartedAndSaysWhatItPrinted(t *testing.T) {
	h := newDeployHost(t)
	ctx := context.Background()
	live := h.deploy("live", ready, "true")
	if err := h.Converge(ctx, []manifest.Deploy{live}, true, nil); err != nil {
		t.Fatal(err)
	}
	kept := h.containersOf(t, live.Project.Name)
	for name, test := range map[string]struct {
		command, migration, reason, output string
		steps                              []string
	}{
		"migration": {ready, "echo refused for hunter2; exit 3", "The migration ended with status 3.", "refused for …", []string{"pull done", "data done", "migrate failed"}},
		"unhealthy": {"echo starting with hunter2; sleep 600", "true", "web is unhealthy.", "starting with …", []string{"pull done", "data done", "migrate done", "start failed"}},
		"stops":     {"echo bye; exit 1", "true", "web is stopped.", "bye", []string{"pull done", "data done", "migrate done", "start failed"}},
		"slow":      {ready, "echo going; sleep 60", "The migration did not end within 3s, and was stopped.", "going", []string{"pull done", "data done", "migrate failed"}},
	} {
		h.MigrateWithin = 20 * time.Second
		if name == "slow" {
			h.MigrateWithin = 3 * time.Second
		}
		next := h.deploy(name, test.command, test.migration)
		if err := h.Converge(ctx, []manifest.Deploy{live, next}, true, nil); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		report := h.report(name)
		if report.State != manifest.DeployFailed || report.Error != test.reason || !strings.Contains(report.Output, test.output) || strings.Contains(report.Output, "hunter2") {
			t.Fatalf("%s: %+v", name, report)
		}
		if !reflect.DeepEqual(h.stepNames(name), test.steps) {
			t.Fatalf("%s: steps %v", name, h.stepNames(name))
		}
		if left := h.containersOf(t, next.Project.Name); len(left) != 0 {
			t.Fatalf("%s left %v", name, left)
		}
		// Again: it stays failed, and nothing of it starts.
		_ = h.Converge(ctx, []manifest.Deploy{live, next}, false, nil)
		if left := h.containersOf(t, next.Project.Name); len(left) != 0 {
			t.Fatalf("%s started again: %v", name, left)
		}
	}
	if now := h.containersOf(t, live.Project.Name); now[0].id != kept[0].id || !strings.Contains(now[0].status+now[1].status, "healthy") {
		t.Fatalf("the live one changed: %v, then %v", kept, now)
	}
}

// A secret that starts with another is blanked whole, and one of several lines a line at a time.
func TestNoPartOfASecretIsLeftInWhatIsKept(t *testing.T) {
	root := t.TempDir()
	project := manifest.Project{Name: "p"}
	for name, value := range map[string]string{"short": "hunter2", "long": "hunter2-extra\n", "key": "-----BEGIN KEY-----\nabcdefghij\nxy\n"} {
		file := filepath.Join("secrets", name)
		_ = os.MkdirAll(filepath.Join(root, "p", "secrets"), 0o700)
		if err := os.WriteFile(filepath.Join(root, "p", file), []byte(value), 0o600); err != nil {
			t.Fatal(err)
		}
		project.Secrets = append(project.Secrets, manifest.Secret{Name: name, File: file})
	}
	redact := (&Deployer{Applier: Applier{Root: root}}).redactor(project)
	if got := redact("a=hunter2-extra b=hunter2 abcdefghij proxy"); got != "a=… b=… … proxy" {
		t.Fatalf("kept %q", got)
	}
}

// A connector of another version starts beside the old one. Requests to whichever answers, as Cloudflare's edge
// sends them, never find none, and one that never gets healthy leaves the old one alone.
func TestAProjectKeptUntilHealthyIsReplacedWithoutAMomentUnanswered(t *testing.T) {
	h := newDeployHost(t)
	ctx := context.Background()
	name := h.prefix + "-edge"
	version := func(service, command string) manifest.Manifest {
		compose, _ := json.Marshal(map[string]any{"name": name, "services": map[string]any{service: map[string]any{
			"image": testImage, "init": true, "command": []string{"sh", "-c", command}, "restart": "unless-stopped", "stop_grace_period": "1s",
			"networks":    map[string]any{"default": map[string]any{"aliases": []string{"connector"}}},
			"healthcheck": map[string]any{"test": []string{"CMD-SHELL", "echo | nc -w 1 127.0.0.1 8080 | grep -q ok"}, "interval": "1s", "retries": 1},
		}}})
		return manifest.Manifest{Projects: []manifest.Project{{Name: name, Services: []string{service}, Files: map[string]string{"compose.yml": string(compose)}, KeepUntilHealthy: true}}}
	}
	serving := "sleep 2; exec nc -lk -p 8080 -e echo ok"
	services := func() (names []string) {
		for _, container := range h.containersOf(t, name) {
			names = append(names, container.service)
		}
		sort.Strings(names)
		return names
	}
	until := func(m manifest.Manifest, want ...string) {
		t.Helper()
		for deadline := time.Now().Add(30 * time.Second); ; time.Sleep(200 * time.Millisecond) {
			if err := h.Applier.Apply(ctx, m, false); err != nil {
				t.Fatal(err)
			}
			if reflect.DeepEqual(services(), want) {
				break
			}
			if time.Now().After(deadline) {
				t.Fatalf("services %v, not %v", services(), want)
			}
		}
	}
	first := version("one", serving)
	until(first, "one")
	t.Cleanup(func() {
		_, _ = Docker(context.Background(), "", "rm", "-f", name+"-asker")
		_ = h.Applier.Apply(context.Background(), manifest.Manifest{}, false)
	})
	// It waits for the first answer, then counts each ask that no address of the name answered. Where the host's
	// DNS has a search domain, as GitHub's runners do, nslookup asks for the name in it only; getent does not.
	ask := `any() { for at in $(getent ahostsv4 connector | cut -d ' ' -f 1 | sort -u); do echo | nc -w 1 "$at" 8080 2> /dev/null | grep -q ok && return 0; done; return 1; }
until any; do sleep 0.1; done; echo begun; while true; do if any; then echo answered; else echo none; fi; done`
	if output, err := Docker(ctx, "", "run", "-d", "--init", "--name", name+"-asker", "--network", name+"_default", "--dns-search", "search.test", testImage, "sh", "-c", ask); err != nil {
		t.Fatalf("%v: %s", err, output)
	}
	asked := func() string {
		output, _ := Docker(ctx, "", "logs", name+"-asker")
		return string(output)
	}
	for deadline := time.Now().Add(30 * time.Second); !strings.Contains(asked(), "answered"); time.Sleep(100 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("nothing answered: %s", asked())
		}
	}

	until(version("broken", "sleep 600"), "broken", "one")
	time.Sleep(3 * time.Second)
	until(version("broken", "sleep 600"), "broken", "one")
	until(version("two", serving), "two")
	time.Sleep(time.Second)
	if told := asked(); strings.Contains(told, "none") || strings.Count(told, "answered") < 10 {
		t.Fatalf("asked %s", told)
	}
	// The asker is on the project's network, which goes with it.
	_, _ = Docker(ctx, "", "rm", "-f", name+"-asker")
	if err := h.Applier.Apply(ctx, manifest.Manifest{}, false); err != nil {
		t.Fatal(err)
	}
}

func TestAMigrationTheAgentLostSightOfIsWaitedForNotRunAgain(t *testing.T) {
	h := newDeployHost(t)
	deploy := h.deploy("lost", ready, "echo x >> /ran/times; sleep 4; wc -l < /ran/times")
	ctx, stop := context.WithCancel(context.Background())
	go func() {
		for len(h.containersOf(t, deploy.Project.Name)) == 0 {
			time.Sleep(50 * time.Millisecond)
		}
		time.Sleep(time.Second)
		stop()
	}()
	if err := h.Converge(ctx, []manifest.Deploy{deploy}, true, nil); err != nil {
		t.Fatal(err)
	}
	if report := h.report("lost"); report.State != manifest.DeployRunning || report.Error != "" {
		t.Fatalf("the agent's stop changed it: %+v", report)
	}
	again := &Deployer{Applier: h.Applier, Dir: h.Dir, Log: h.Log, Pull: h.Pull, StartWithin: 20 * time.Second}
	if err := again.Converge(context.Background(), []manifest.Deploy{deploy}, false, nil); err != nil {
		t.Fatal(err)
	}
	if report := again.report("lost"); report.State != manifest.DeployStarted || report.MigrationOutput != "1" {
		t.Fatalf("report %+v", report)
	}
}

// forgetful is another agent on the same Docker whose disk kept nothing of the deploys.
func (h *deployHost) forgetful(t *testing.T) *Deployer {
	return &Deployer{Applier: h.Applier, Dir: filepath.Join(t.TempDir(), "deploys"), Log: h.Log, Pull: h.Pull, DataWithin: h.DataWithin, MigrateWithin: h.MigrateWithin, StartWithin: 3 * time.Second}
}

func TestWhatServesIsSymphonysToSayAndIsNeverTakenDownForWhatTheHostForgot(t *testing.T) {
	h := newDeployHost(t)
	ctx := context.Background()
	// Healthy once, then never again: what an agent that starts over would find and fail.
	deploy := h.deploy("live", "touch /tmp/ready; sleep 3; rm /tmp/ready; sleep 600", "echo x >> /ran/times; wc -l < /ran/times")
	if err := h.Converge(ctx, []manifest.Deploy{deploy}, true, nil); err != nil || h.report("live").State != manifest.DeployStarted {
		t.Fatalf("%v, %+v", err, h.report("live"))
	}
	before := h.containersOf(t, deploy.Project.Name)
	for deadline := time.Now().Add(20 * time.Second); ; time.Sleep(200 * time.Millisecond) {
		if health, _ := h.Applier.Health(ctx, map[string][]string{deploy.Project.Name: {"web"}}); health[deploy.Project.Name+"/web"] == Unhealthy {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("it stayed healthy")
		}
	}
	same := func(what string) {
		t.Helper()
		after := h.containersOf(t, deploy.Project.Name)
		if len(after) != len(before) {
			t.Fatalf("%s: %v, then %v", what, before, after)
		}
		for i := range before {
			if before[i].id != after[i].id {
				t.Fatalf("%s: %v, then %v", what, before, after)
			}
		}
	}
	for _, state := range []string{manifest.DeployStarted, "live"} {
		deploy.State = state
		again := h.forgetful(t)
		if err := again.Converge(ctx, []manifest.Deploy{deploy}, false, nil); err != nil || again.report("live").State != manifest.DeployStarted {
			t.Fatalf("%v, %+v", err, again.report("live"))
		}
		same("forgotten while " + state)
		_ = again.change("live", func(report *manifest.DeployReport) { report.State, report.Error = manifest.DeployFailed, "stale" })
		if err := again.Converge(ctx, []manifest.Deploy{deploy}, false, nil); err != nil || again.report("live").Error != "" {
			t.Fatalf("%v, %+v", err, again.report("live"))
		}
		same("failed on disk while " + state)
	}

	// Its container gone, it is made again, and what migrated once does not migrate again.
	for _, container := range before {
		if container.service == "web" {
			_, _ = Docker(ctx, "", "rm", "-f", container.id)
		}
	}
	if err := h.forgetful(t).Converge(ctx, []manifest.Deploy{deploy}, false, nil); err != nil {
		t.Fatal(err)
	}
	if web, err := h.Applier.containerOf(ctx, deploy.Project.Name, "web"); err != nil || web.state != "running" {
		t.Fatalf("web %+v, %v", web, err)
	}
	for _, run := range h.runs {
		if strings.Contains(run, "down") {
			t.Fatalf("ran %s", run)
		}
	}
}

func TestAFinishedMigrationIsNotRunAgainByAnAgentThatForgotIt(t *testing.T) {
	h := newDeployHost(t)
	ctx := context.Background()
	deploy := h.deploy("once", ready, "echo x >> /ran/times; wc -l < /ran/times")
	if err := h.Converge(ctx, []manifest.Deploy{deploy}, true, nil); err != nil {
		t.Fatal(err)
	}
	again := h.forgetful(t)
	again.StartWithin = 20 * time.Second
	if err := again.Converge(ctx, []manifest.Deploy{deploy}, true, nil); err != nil {
		t.Fatal(err)
	}
	if report := again.report("once"); report.State != manifest.DeployStarted || report.MigrationOutput != "1" {
		t.Fatalf("report %+v", report)
	}
	times, err := Docker(ctx, "", "run", "--rm", "-v", deploy.Project.Name+"_ran:/ran", testImage, "wc", "-l", "/ran/times")
	if err != nil || !strings.HasPrefix(strings.TrimSpace(string(times)), "1 ") {
		t.Fatalf("migrated %s times, %v", times, err)
	}
}

func TestADeployWhoseStateCanNotBeKeptFailsAtThatStep(t *testing.T) {
	h := newDeployHost(t)
	// A file where the folder of the states is to be.
	if err := os.WriteFile(h.Dir, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	deploy := h.deploy("unkept", ready, "true")
	if err := h.Converge(context.Background(), []manifest.Deploy{deploy}, true, nil); err != nil {
		t.Fatal(err)
	}
	if report := h.report("unkept"); report.State != manifest.DeployFailed || !strings.Contains(report.Error, "where the deploy stands could not be kept") {
		t.Fatalf("report %+v", report)
	}
	if left := h.containersOf(t, deploy.Project.Name); len(left) != 0 {
		t.Fatalf("left %v", left)
	}
}

func TestADeployWaitsForWhatDoesNotAnswerAndFailsOnARefusal(t *testing.T) {
	h := newDeployHost(t)
	ctx := context.Background()
	away := errors.New("Symphony does not answer")
	h.Retry = func(err error) bool { return errors.Is(err, away) }
	deploy := h.deploy("pulls", ready, "true")
	deploy.Images = []string{"ghcr.io/nobody/none@sha256:" + strings.Repeat("0", 64)}
	h.pullErr = away
	_ = h.Converge(ctx, []manifest.Deploy{deploy}, true, nil)
	if report := h.report("pulls"); report.State != manifest.DeployRunning {
		t.Fatalf("report %+v", report)
	}
	h.pullErr = errors.New("ghcr.io refused it")
	_ = h.Converge(ctx, []manifest.Deploy{deploy}, true, nil)
	if report := h.report("pulls"); report.State != manifest.DeployFailed || report.Error != "ghcr.io refused it" || len(h.pulled) != 2 {
		t.Fatalf("report %+v after %v", report, h.pulled)
	}

	blocked := h.deploy("blocked", ready, "true")
	_ = h.Converge(ctx, []manifest.Deploy{blocked}, true, errors.New("r-production: no such image"))
	if report := h.report("blocked"); report.State != manifest.DeployFailed || report.Error != "r-production: no such image" {
		t.Fatalf("report %+v", report)
	}
	dataless := h.deploy("dataless", ready, "true")
	dataless.Data, h.DataWithin = h.prefix+"-none", time.Second
	_ = h.Converge(ctx, []manifest.Deploy{dataless}, true, nil)
	if report := h.report("dataless"); report.State != manifest.DeployFailed || !strings.Contains(report.Error, "has no containers") {
		t.Fatalf("report %+v", report)
	}
}

func TestAProjectStartedByHandIsReadKeptJoinedAndRemovedWithoutMakingItAnew(t *testing.T) {
	h := newDeployHost(t)
	ctx := context.Background()
	folder := filepath.Join(filepath.Dir(h.Dir), "by-hand")
	if err := os.MkdirAll(filepath.Join(folder, "secrets"), 0o700); err != nil {
		t.Fatal(err)
	}
	secret := filepath.Join(folder, "secrets", "postgres_password")
	if err := os.WriteFile(secret, []byte("hunter2\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	name, network := h.prefix+"-hand", h.prefix+"-edge"
	compose := `{"services":{"postgres":{"image":"` + testImage + `","init":true,"mem_limit":"64m","command":["sleep","600"],"environment":{"PLAIN":"never reported"},"volumes":["data:/data","/unnamed"],"secrets":["postgres_password"]}},
"volumes":{"data":{}},"secrets":{"postgres_password":{"file":"./secrets/postgres_password"}}}`
	if err := os.WriteFile(filepath.Join(folder, "compose.yml"), []byte(compose), 0o644); err != nil {
		t.Fatal(err)
	}
	if output, err := Docker(ctx, folder, "compose", "-p", name, "up", "-d"); err != nil {
		t.Fatalf("%v: %s", err, output)
	}
	before, err := h.Applier.ReadProjects(ctx, []string{name, h.prefix + "-none"})
	if err != nil {
		t.Fatal(err)
	}
	container := before[0].Containers[0]
	if container.Service != "postgres" || container.MemoryMB != 64 || container.Folder != folder || container.State != "running" || !reflect.DeepEqual(container.Secrets, []string{"postgres_password"}) ||
		len(container.Volumes) != 2 || !reflect.DeepEqual(before[0].Networks, []string{name + "_default"}) || len(before[1].Containers) != 0 {
		t.Fatalf("facts %+v", before)
	}
	told, _ := json.Marshal(before)
	if strings.Contains(string(told), "hunter2") || strings.Contains(string(told), "never reported") || !strings.Contains(string(told), `"path":"`+secret+`","size":8,"mode":"0644"`) {
		t.Fatalf("facts %s", told)
	}
	if after, _ := h.Applier.ReadProjects(ctx, []string{name, h.prefix + "-none"}); !reflect.DeepEqual(before, after) {
		t.Fatalf("reading changed it: %+v, then %+v", before, after)
	}
	// alpine has no psql: a data service that can't be opened says why, and no password.
	if container.Check == "" || container.Check == manifest.ServesApp || strings.Contains(container.Check, "hunter2") {
		t.Fatalf("check %q", container.Check)
	}
	passwords, err := h.Applier.ReadPasswords(ctx, name, map[string]string{"postgres": "postgres_password"})
	if err != nil || passwords["postgres"] != "hunter2" {
		t.Fatalf("passwords %v, %v", passwords, err)
	}
	if _, err := h.Applier.ReadPasswords(ctx, name, map[string]string{"redis": "redis_password"}); err == nil {
		t.Fatal("a service that is not there has a password")
	}

	if err := h.Applier.EnsureNetworks(ctx, []string{network}); err != nil {
		t.Fatal(err)
	}
	adopted := manifest.Adopted{Project: name, Folder: folder, Services: []string{"postgres"}, Joins: []manifest.Join{{Service: "postgres", Network: network, Alias: "db"}}}
	for range 2 {
		if reports := h.Applier.Adopt(ctx, []manifest.Adopted{adopted}); !reflect.DeepEqual(reports[0], manifest.AdoptedReport{Project: name, State: manifest.AdoptedKept, Aliases: map[string]bool{"db": true}}) {
			t.Fatalf("reports %v", reports)
		}
	}
	if health, err := h.Applier.Health(ctx, map[string][]string{name: {"postgres"}}); err != nil || health[name+"/postgres"] != Running {
		t.Fatalf("health %v, %v", health, err)
	}
	after, _ := h.Applier.ReadProjects(ctx, []string{name})
	if now := after[0].Containers[0]; now.ID != container.ID || now.StartedAt != container.StartedAt || !reflect.DeepEqual(now.Networks, []string{network, name + "_default"}) {
		t.Fatalf("joined %+v", now)
	}

	// Put on the network again without its alias, as by a person: it is said, and the container is not cut off for it.
	for _, args := range [][]string{{"network", "disconnect", network, container.ID}, {"network", "connect", network, container.ID}} {
		if output, err := Docker(ctx, "", args...); err != nil {
			t.Fatalf("%v: %s", err, output)
		}
	}
	if report := h.Applier.Adopt(ctx, []manifest.Adopted{adopted})[0]; report.State != manifest.AdoptedKept || !reflect.DeepEqual(report.Aliases, map[string]bool{"db": false}) {
		t.Fatalf("report %+v", report)
	}
	if bare, _ := h.Applier.ReadProjects(ctx, []string{name}); !reflect.DeepEqual(bare[0].Containers[0].Networks, []string{network, name + "_default"}) || bare[0].Containers[0].StartedAt != container.StartedAt {
		t.Fatalf("it was touched: %+v", bare[0].Containers[0])
	}
	if _, err := Docker(ctx, "", "network", "disconnect", network, container.ID); err != nil {
		t.Fatal(err)
	}

	// A command someone ran on the service is not the service: it is never started again, joined or read.
	if output, err := Docker(ctx, folder, "compose", "-p", name, "run", "--name", name+"-ran", "postgres", "sh", "-c", "echo ran >> /data/ran"); err != nil {
		t.Fatalf("%v: %s", err, output)
	}
	for range 2 {
		if reports := h.Applier.Adopt(ctx, []manifest.Adopted{adopted}); reports[0].State != manifest.AdoptedKept {
			t.Fatalf("reports %v", reports)
		}
	}
	if times, err := Docker(ctx, "", "exec", container.ID, "cat", "/data/ran"); err != nil || string(times) != "ran\n" {
		t.Fatalf("the command ran again: %s, %v", times, err)
	}
	if facts, err := h.Applier.ReadProjects(ctx, []string{name}); err != nil || len(facts[0].Containers) != 1 {
		t.Fatalf("facts %+v, %v", facts, err)
	}
	_, _ = Docker(ctx, "", "stop", "-t", "0", container.ID)
	if health, err := h.Applier.Health(ctx, map[string][]string{name: {"postgres"}}); err != nil || health[name+"/postgres"] != Stopped {
		t.Fatalf("health %v, %v", health, err)
	}
	if reports := h.Applier.Adopt(ctx, []manifest.Adopted{adopted}); reports[0].State != manifest.AdoptedKept {
		t.Fatalf("reports %v", reports)
	}
	if service, err := h.Applier.containerOf(ctx, name, "postgres"); err != nil || service.id != container.ID || service.state != "running" {
		t.Fatalf("the service is %+v, %v", service, err)
	}
	if health, err := h.Applier.Health(ctx, map[string][]string{name: {"postgres"}}); err != nil || health[name+"/postgres"] != Running {
		t.Fatalf("the ended command is taken for the service: %v, %v", health, err)
	}
	if _, err := Docker(ctx, "", "rm", "-v", name+"-ran"); err != nil {
		t.Fatal(err)
	}

	// Stopped, it starts again; gone, it is made again on the same volume.
	for _, args := range [][]string{{"stop", "-t", "0", container.ID}, {"rm", "-f", "-v", container.ID}} {
		_, _ = Docker(ctx, "", args...)
		if reports := h.Applier.Adopt(ctx, []manifest.Adopted{adopted}); reports[0].State != manifest.AdoptedKept {
			t.Fatalf("reports %v", reports)
		}
		if found := h.containersOf(t, name); len(found) != 1 || found[0].state != "running" {
			t.Fatalf("after docker %v: %v", args, found)
		}
	}

	elsewhere := adopted
	elsewhere.Folder, elsewhere.Remove = t.TempDir(), true
	if reports := h.Applier.Adopt(ctx, []manifest.Adopted{elsewhere}); reports[0].State != manifest.AdoptedFailed || len(h.containersOf(t, name)) != 1 {
		t.Fatalf("another folder's project: %v", reports)
	}
	removed := adopted
	removed.Remove = true
	for _, both := range [][]manifest.Adopted{{adopted, removed}, {removed, adopted}} {
		states := map[string]bool{}
		for _, report := range h.Applier.Adopt(ctx, both) {
			states[report.State] = true
		}
		if !states[manifest.AdoptedKept] || !states[manifest.AdoptedFailed] || len(h.containersOf(t, name)) != 1 {
			t.Fatalf("a project to keep and to remove: %v", states)
		}
	}
	unnamed := func() string {
		output, _ := Docker(ctx, "", "volume", "ls", "-q", "--filter", "label=com.docker.volume.anonymous")
		return string(output)
	}
	last, _ := h.Applier.ReadProjects(ctx, []string{name})
	volumes := last[0].Containers[0].Volumes
	t.Cleanup(func() {
		for _, volume := range volumes {
			_, _ = Docker(context.Background(), "", "volume", "rm", volume)
		}
	})
	adopted = removed
	if reports := h.Applier.Adopt(ctx, []manifest.Adopted{adopted}); reports[0].State != manifest.AdoptedRemoved {
		t.Fatalf("reports %v", reports)
	}
	gone, _ := h.Applier.ReadProjects(ctx, []string{name})
	if len(gone[0].Containers) != 0 || len(gone[0].Networks) != 0 || !reflect.DeepEqual(gone[0].Volumes, []string{name + "_data"}) {
		t.Fatalf("removed %+v", gone[0])
	}
	// A volume it never named is data too.
	for _, volume := range volumes {
		if volume != name+"_data" && !strings.Contains(unnamed(), volume) {
			t.Fatalf("the volume %s went", volume)
		}
	}
	if _, err := os.Stat(secret); err != nil {
		t.Fatalf("its files went: %v", err)
	}
}

// The way out of a container is the network whose name sorts first, unless a priority says otherwise.
func TestAJoinedContainerKeepsItsWayOut(t *testing.T) {
	h := newDeployHost(t)
	ctx := context.Background()
	own, edge, container := h.prefix+"-own", h.prefix+"-edge", h.prefix+"-c"
	for _, network := range []string{own, edge} {
		if err := h.Applier.EnsureNetworks(ctx, []string{network}); err != nil {
			t.Fatal(err)
		}
	}
	if output, err := Docker(ctx, "", "run", "-d", "--init", "--name", container, "--network", own, testImage, "sleep", "600"); err != nil {
		t.Fatalf("%v: %s", err, output)
	}
	route := func() string {
		output, _ := Docker(ctx, "", "exec", container, "ip", "route", "show", "default")
		way, _, _ := strings.Cut(string(output), "\n")
		return way
	}
	before := route()
	if err := h.Applier.join(ctx, listedContainer{id: container, name: container, networks: []string{own}}, manifest.Join{Network: edge, Alias: "site"}); err != nil {
		t.Fatal(err)
	}
	if after := route(); before == "" || after != before {
		t.Fatalf("the way out was %q, and is %q", before, after)
	}
}

func TestADockerWithoutThePriorityIsAskedOnlyWhereTheWayOutStays(t *testing.T) {
	var asked []string
	a := Applier{Run: func(_ context.Context, _ string, args ...string) ([]byte, error) {
		asked = append(asked, strings.Join(args, " "))
		if strings.Contains(asked[len(asked)-1], "gw-priority") {
			return []byte("unknown flag: --gw-priority"), errors.New("exit status 125")
		}
		return nil, nil
	}}
	join := manifest.Join{Network: "edge"}
	if err := a.join(context.Background(), listedContainer{id: "c", networks: []string{"app"}}, join); err != nil || asked[1] != "network connect edge c" {
		t.Fatalf("%v, asked %v", err, asked)
	}
	asked = nil
	if err := a.join(context.Background(), listedContainer{id: "c", name: "site-1", networks: []string{"own"}}, join); err == nil || !strings.Contains(err.Error(), "update it to 28") || len(asked) != 1 {
		t.Fatalf("%v, asked %v", err, asked)
	}
}

// A container gone between the list and the inspect fails it with the others' answers printed.
func TestAFailedReadingSaysDockersWordsAndNothingOfTheContainers(t *testing.T) {
	a := Applier{Run: func(_ context.Context, _ string, args ...string) ([]byte, error) {
		if args[0] == "ps" {
			return []byte("c1|db-1|db|/opt/data|running|Up|data_default|\nc2|old-1|old|/opt/data|running|Up|data_default|\n"), nil
		}
		if command := strings.Join(args, " "); strings.Contains(command, ".Config.Env") || !strings.Contains(command, "--format") {
			t.Errorf("asked for the environment: %s", command)
		}
		return []byte("{\"Id\":\"c1\",\"Labels\":\"marker\"}\nError: No such container: c2"), errors.New("exit status 1")
	}}
	_, err := a.ReadProjects(context.Background(), []string{"data"})
	if err == nil || err.Error() != "data: docker inspect: exit status 1: Error: No such container: c2" {
		t.Fatalf("%v", err)
	}
}
