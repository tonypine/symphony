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
		for kind, args := range map[string][]string{"container": {"rm", "-f"}, "volume": {"rm"}, "network": {"rm"}} {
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
		ID: id, Images: []string{testImage}, Migration: "migrate",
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
	// It waits for the first answer, then counts each ask that no address of the name answered.
	ask := `any() { for at in $(nslookup connector 2> /dev/null | sed -n 's/^Address: \([0-9.]*\)$/\1/p'); do echo | nc -w 1 "$at" 8080 2> /dev/null | grep -q ok && return 0; done; return 1; }
until any; do sleep 0.1; done; echo begun; while true; do if any; then echo answered; else echo none; fi; done`
	if output, err := Docker(ctx, "", "run", "-d", "--init", "--name", name+"-asker", "--network", name+"_default", testImage, "sh", "-c", ask); err != nil {
		t.Fatalf("%v: %s", err, output)
	}
	asked := func() string {
		output, _ := Docker(ctx, "", "logs", name+"-asker")
		return string(output)
	}
	for !strings.Contains(asked(), "answered") {
		time.Sleep(100 * time.Millisecond)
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
	compose := `{"services":{"postgres":{"image":"` + testImage + `","init":true,"command":["sleep","600"],"environment":{"PLAIN":"never reported"},"volumes":["data:/data"],"secrets":["postgres_password"]}},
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
	if container.Service != "postgres" || container.Folder != folder || container.State != "running" || !reflect.DeepEqual(container.Secrets, []string{"postgres_password"}) ||
		!reflect.DeepEqual(container.Volumes, []string{name + "_data"}) || !reflect.DeepEqual(before[0].Networks, []string{name + "_default"}) || len(before[1].Containers) != 0 {
		t.Fatalf("facts %+v", before)
	}
	told, _ := json.Marshal(before)
	if strings.Contains(string(told), "hunter2") || strings.Contains(string(told), "never reported") || !strings.Contains(string(told), `"path":"`+secret+`","size":8,"mode":"0644"`) {
		t.Fatalf("facts %s", told)
	}
	if after, _ := h.Applier.ReadProjects(ctx, []string{name, h.prefix + "-none"}); !reflect.DeepEqual(before, after) {
		t.Fatalf("reading changed it: %+v, then %+v", before, after)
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
		if reports := h.Applier.Adopt(ctx, []manifest.Adopted{adopted}); reports[0] != (manifest.AdoptedReport{Project: name, State: manifest.AdoptedKept}) {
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

	// Stopped, it starts again; gone, it is made again on the same volume.
	for _, args := range [][]string{{"stop", "-t", "0", container.ID}, {"rm", "-f", container.ID}} {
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
	adopted.Remove = true
	if reports := h.Applier.Adopt(ctx, []manifest.Adopted{adopted}); reports[0].State != manifest.AdoptedRemoved {
		t.Fatalf("reports %v", reports)
	}
	gone, _ := h.Applier.ReadProjects(ctx, []string{name})
	if len(gone[0].Containers) != 0 || len(gone[0].Networks) != 0 || !reflect.DeepEqual(gone[0].Volumes, []string{name + "_data"}) {
		t.Fatalf("removed %+v", gone[0])
	}
	if _, err := os.Stat(secret); err != nil {
		t.Fatalf("its files went: %v", err)
	}
}
