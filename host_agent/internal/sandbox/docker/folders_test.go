package docker

import (
	"context"
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/egress"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

const boxName = "symphony-sbx-formbricks-SY-1"

// madeBeforeVolumes leaves f with the ticket's sandbox as an agent before keptFolders made it, from an older run image.
func madeBeforeVolumes(t *testing.T, f fixture) {
	t.Helper()
	if _, err := f.driver.Create(context.Background(), parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	for name, says := range map[string]string{"image-of-": "ghcr.io/tonypine/symphony-run:old\n", "only-workspace-volume-": ""} {
		if err := os.WriteFile(filepath.Join(f.state, name+boxName), []byte(says), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Remove(filepath.Join(f.state, "argv")); err != nil {
		t.Fatal(err)
	}
}

func TestASandboxMadeAgainMountsTheVolumesItHadAndCopiesNothing(t *testing.T) {
	f := setup(t)
	madeBeforeVolumes(t, f)
	if err := os.Remove(filepath.Join(f.state, "only-workspace-volume-"+boxName)); err != nil {
		t.Fatal(err)
	}
	if _, err := f.driver.Create(context.Background(), parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	create := f.linesStarting(t, "create ")
	if len(create) != 1 {
		t.Fatalf("creates %q", create)
	}
	for _, folder := range keptFolders {
		if want := "type=volume,src=" + boxName + folder.volumeSuffix + ",dst=" + folder.path; !strings.Contains(create[0], want) {
			t.Errorf("create lacks %q: %s", want, create[0])
		}
	}
	if copies, removed := f.linesStarting(t, "cp "), f.linesStarting(t, "volume rm "); len(copies)+len(removed) != 0 {
		t.Fatalf("copies %q, volumes removed %q", copies, removed)
	}
}

func TestASandboxMadeBeforeItsFoldersHadVolumesIsCopiedIntoThemBeforeItGoes(t *testing.T) {
	f := setup(t)
	madeBeforeVolumes(t, f)
	if _, err := f.driver.Create(context.Background(), parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	carrier := boxName + "-carrier"
	copied, err := os.ReadFile(filepath.Join(f.state, "copied-"+carrier))
	if want := fmt.Sprintf("%s:/home/runner to %s:/home\n%s:/tmp to %s:/\n", boxName, carrier, boxName, carrier); err != nil || string(copied) != want {
		t.Fatalf("copied %q, %v; want %q", copied, err, want)
	}
	// In order: the container ends, the volumes are filled through the carrier, the carrier and the container go, and the
	// new one is made on the same volumes.
	lines := f.commandLines(t)
	at := func(prefix string) int {
		return slices.IndexFunc(lines, func(line string) bool { return strings.HasPrefix(line, prefix) })
	}
	order := []int{at("kill " + boxName), at("create --name " + carrier + " "), at("cp " + boxName), slices.Index(lines, "rm -f "+boxName), at("create --name " + boxName + " ")}
	if order[0] < 0 || !slices.IsSorted(order) {
		t.Fatalf("order %v in %q", order, lines)
	}
	if create := lines[order[1]]; !strings.Contains(create, "src="+boxName+"-home,dst=/home/runner") || !strings.Contains(create, "src="+boxName+"-tmp,dst=/tmp") || strings.Contains(create, "/work") {
		t.Fatalf("the carrier: %s", create)
	}
	if _, err := os.Stat(filepath.Join(f.state, "container-"+carrier)); !os.IsNotExist(err) {
		t.Fatalf("the carrier stays: %v", err)
	}
}

// The host restarted: the stopped sandbox's control folder went with /run, and Docker reads nothing of it without one.
func TestAStoppedSandboxWhoseControlFolderIsGoneIsStillCopied(t *testing.T) {
	f := setup(t)
	madeBeforeVolumes(t, f)
	_ = os.WriteFile(filepath.Join(f.state, "container-"+boxName), []byte("exited"), 0o644)
	if err := os.RemoveAll(filepath.Join(f.control, "formbricks-SY-1")); err != nil {
		t.Fatal(err)
	}
	if _, err := f.restarted().Create(context.Background(), parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	if kills, copies := f.linesStarting(t, "kill "), f.linesStarting(t, "cp "+boxName); len(kills) != 0 || len(copies) != 2 {
		t.Fatalf("kills %q, copies %q", kills, copies)
	}
}

func TestASandboxThatCannotBeCopiedStaysAndIsTriedAgain(t *testing.T) {
	f := setup(t)
	madeBeforeVolumes(t, f)
	t.Setenv("FAKE_COPY_FAILS", "no space left on device")
	_, err := f.driver.Create(context.Background(), parsedSpec(t))
	if err == nil || !strings.Contains(err.Error(), "what its last runs left in it could not be kept: /home/runner: ") || !strings.Contains(err.Error(), "no space left on device") {
		t.Fatalf("error %v", err)
	}
	if removed := f.linesStarting(t, "rm -f "+boxName); slices.Contains(removed, "rm -f "+boxName) {
		t.Fatalf("the sandbox went: %q", removed)
	}
	t.Setenv("FAKE_COPY_FAILS", "")
	if _, err := f.driver.Create(context.Background(), parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	if removed := f.linesStarting(t, "rm -f "+boxName); !slices.Contains(removed, "rm -f "+boxName) {
		t.Fatalf("removed %q", removed)
	}
}

// A pid kept past the container that had it may be another process's: the records go at each start, and at no other time.
func TestTheProcessRecordsGoEachTimeTheContainerIsStarted(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	forgotten := "exec " + boxName + " rm -rf /home/runner/.symphony/app-environments /home/runner/.symphony-android"
	for _, step := range []struct {
		status string
		want   int
	}{{"", 1}, {"running", 1}, {"exited", 2}} {
		if step.status != "" {
			_ = os.WriteFile(filepath.Join(f.state, "container-"+boxName), []byte(step.status), 0o644)
		}
		if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
			t.Fatal(err)
		}
		if lines := f.linesStarting(t, "exec "+boxName+" rm "); len(lines) != step.want || lines[0] != forgotten {
			t.Fatalf("%q: %q", step.status, lines)
		}
	}
}

// What the driver takes for the home folder and the process records is what the image, the runner and the adapter have.
func TestTheHomeFolderAndTheProcessRecordsAreTheImagesTheRunnersAndTheAdapters(t *testing.T) {
	for file, says := range map[string][]string{
		"images/run/Dockerfile":                         {"useradd --create-home --uid 1000 --shell /bin/sh runner", "USER runner"},
		"lib/symphony_elixir/runner/app_environment.ex": {`Path.join(System.user_home!(), "` + processRecords[0] + `")`},
		"adapters/android-appium/lib/host.mjs":          {`join(home, "` + processRecords[1] + `")`},
	} {
		text, err := os.ReadFile(filepath.Join("../../../..", file))
		if err != nil {
			t.Fatal(err)
		}
		for _, want := range says {
			if !strings.Contains(string(text), want) {
				t.Errorf("%s lacks %q", file, want)
			}
		}
	}
	if homeDir != "/home/runner" {
		t.Error(homeDir)
	}
}

// An integration test with Docker: a sandbox is made again on a new image, from one an agent before the volumes made and
// from its own, and each time what a run left is where the next run reads it.
func TestWhatARunLeftIsInTheSandboxMadeAgainOnRealDocker(t *testing.T) {
	if runtime.GOOS != "linux" || exec.Command("docker", "version").Run() != nil {
		t.Skip("no Docker daemon of this Linux machine answers")
	}
	key := fmt.Sprintf("folders-%d", time.Now().UnixNano())
	docker := func(args ...string) string {
		t.Helper()
		output, err := exec.Command("docker", args...).CombinedOutput()
		if err != nil {
			t.Fatalf("docker %s: %v\n%s", strings.Join(args, " "), err, output)
		}
		return strings.TrimSpace(string(output))
	}
	image := func(version string) string {
		t.Helper()
		folder, name := t.TempDir(), "symphony-test-"+key+":"+version
		dockerfile := "FROM debian:bookworm-slim\nRUN useradd --create-home --uid 1000 --shell /bin/sh runner && mkdir -p /work /usr/local/share/mise && chown runner:runner /work && echo " + version + " > /version\nUSER runner\nWORKDIR /work\n"
		if err := os.WriteFile(filepath.Join(folder, "Dockerfile"), []byte(dockerfile), 0o644); err != nil {
			t.Fatal(err)
		}
		if output, err := exec.Command("docker", "build", "-q", "-t", name, folder).CombinedOutput(); err != nil {
			t.Skipf("no test image: %s", output)
		}
		t.Cleanup(func() { _ = exec.Command("docker", "image", "rm", "-f", name).Run() })
		return name
	}
	proxy := egress.New(log.New(io.Discard, "", 0))
	defer proxy.Close()
	roots, err := os.MkdirTemp("/tmp", "sbx")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(roots)
	if err := os.Chmod(roots, 0o755); err != nil {
		t.Fatal(err)
	}
	driver := New(proxy)
	driver.ProxyPort, driver.Firewall = 0, "true"
	driver.ControlRoot, driver.RunnerRoot, driver.RuntimeRoot = filepath.Join(roots, "control"), filepath.Join(roots, "runners"), filepath.Join(roots, "runtimes")
	driver.AdapterRoot, driver.StateRoot, driver.KVMDevice = filepath.Join(roots, "adapters"), filepath.Join(roots, "state"), "/dev/null/none"
	spec := parsedSpec(t)
	spec.Ticket.RepoKey, spec.Ticket.IssueID = "test", key
	spec.Manifest.Toolchain.Runtimes = nil
	ctx := context.Background()
	ticket := spec.SandboxKey()
	box := containerName(ticket)
	defer func() {
		if err := driver.Remove(ctx, sandbox.Sandbox{Key: ticket}); err != nil {
			t.Error(err)
		}
		if left := docker("volume", "ls", "-q", "--filter", "label=symphony.ticket="+ticket); left != "" {
			t.Errorf("volumes left: %s", left)
		}
	}()

	left := map[string]string{
		"/home/runner/.claude/projects/-work/session-1.jsonl":     "the session",
		"/home/runner/.claude/projects/-work/memory/MEMORY.md":    "the notes",
		"/home/runner/.symphony-runner/run-1/reports.log":         "the reports not sent",
		"/home/runner/qa-evidence-" + key + "/screenshots/01.png": "the evidence",
		"/tmp/browser-state/cookies.json":                         "the browser",
		"/work/clone":                                             "the work",
	}
	reads := func(when, version string) {
		t.Helper()
		if got := docker("exec", box, "cat", "/version"); got != version {
			t.Fatalf("%s: image %s, want %s", when, got, version)
		}
		for file, want := range left {
			if got := docker("exec", box, "sh", "-c", `stat -c '%U %a' "$1" && cat "$1" && echo more >> "$1.next"`, "read", file); got != "runner 600\n"+want {
				t.Errorf("%s: %s is %q", when, file, got)
			}
		}
		if got := docker("exec", box, "sh", "-c", `stat -c '%U %a' /tmp /home/runner; ls -A /home/runner/.symphony`); got != "root 1777\nrunner 755" && got != "root 1777\nrunner 700" {
			t.Errorf("%s: the folders are %q", when, got)
		}
		t.Logf("%s: container %.12s of image %s has all %d files, written by the run before", when, docker("inspect", "-f", "{{.Id}}", box), version, len(left))
	}

	// As the agents before the volumes made it: only the workspace is outside the container.
	oldImage := image("old")
	control := filepath.Join(driver.ControlRoot, ticket)
	if err := sharedDir(driver.ControlRoot, control); err != nil {
		t.Fatal(err)
	}
	docker("create", "--name", box, "--init", "--label", "symphony.ticket="+ticket, "--mount", "type=volume,src="+box+"-work,dst=/work",
		"--mount", "type=bind,src="+control+",dst=/run/symphony", "--entrypoint", "sleep", oldImage, "infinity")
	docker("start", box)
	for file, says := range left {
		docker("exec", box, "sh", "-c", `umask 077; mkdir -p "${1%/*}" && printf %s "$2" > "$1"`, "write", file, says)
	}
	docker("exec", box, "sh", "-c", "mkdir -p ~/.symphony/app-environments && echo '{\"pgid\":7}' > ~/.symphony/app-environments/7.json")
	// Written as its processes still run, and stopped by a restart of the host, which loses /run.
	docker("stop", "-t", "1", box)
	if err := os.RemoveAll(control); err != nil {
		t.Fatal(err)
	}

	for _, version := range []string{"new", "newer"} {
		spec.Image = image(version)
		if _, err := driver.Create(ctx, spec); err != nil {
			t.Fatal(err)
		}
		reads("made again on the "+version+" image", version)
	}

	// Its container is gone, by no hand of the agent's: the next run's sandbox has all of it too.
	docker("rm", "-f", box)
	if _, err := driver.Create(ctx, spec); err != nil {
		t.Fatal(err)
	}
	reads("made again after its container was gone", "newer")
}
