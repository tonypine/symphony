package docker

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

// reservingSpec is a spec of a Symphony that set the host limits: the room its sandboxes share, and the run's reserve.
func reservingSpec(t *testing.T) sandbox.Spec {
	t.Helper()
	spec, err := sandbox.ParseSpec([]byte(strings.Replace(specJSON, `"limits": {"cpus": 2, "memory_mb": 4096}`, `"limits": {"cpus": 6, "memory_mb": 8000, "memory_reservation_mb": 2048}`, 1)))
	if err != nil {
		t.Fatal(err)
	}
	return spec
}

func (f fixture) memoryUse(t *testing.T, use string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(f.state, "memory-use"), []byte(use), 0o644); err != nil {
		t.Fatal(err)
	}
}

// beside is what one of two runs works by that may use mostMB.
func beside(mostMB int) sandbox.MemoryShare {
	return sandbox.MemoryShare{GuaranteedMB: 2048, MostMB: mostMB, SharedBy: 2}
}

func TestASandboxAndItsServicesAreGivenTheMostTheyMayUse(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	if err := f.driver.GiveMemory(ctx, sandbox.Sandbox{Key: "formbricks-SY-1"}, beside(3000)); err == nil || err.Error() != "sandbox formbricks-SY-1 is not one this agent set up" {
		t.Fatalf("error %v", err)
	}
	box, err := f.driver.Create(ctx, reservingSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	if err := f.driver.GiveMemory(ctx, box, beside(3000)); err != nil {
		t.Fatal(err)
	}
	if updates := f.linesStarting(t, "update "); len(updates) != 1 || updates[0] != "update --cpus 6 --memory 3000m --memory-swap 3000m --memory-reservation 2048m symphony-sbx-formbricks-SY-1" {
		t.Fatalf("updates %q", updates)
	}

	// With a service whose use can't be read, the service keeps its part and the sandbox has the rest; less than the guarantee is all guaranteed.
	f.runService(t, "postgres", "postgres:16")
	if err := f.driver.GiveMemory(ctx, box, beside(2048)); err != nil {
		t.Fatal(err)
	}
	updates := f.linesStarting(t, "update ")
	want := []string{
		"update --cpus 0.5 --memory 512m --memory-swap 512m --memory-reservation 512m symphony-svc-formbricks-SY-1-postgres",
		"update --cpus 5.5 --memory 1536m --memory-swap 1536m --memory-reservation 1536m symphony-sbx-formbricks-SY-1",
	}
	if len(updates) != 3 || updates[1] != want[0] || updates[2] != want[1] {
		t.Fatalf("updates %q", updates)
	}

	// What it used when the system killed a process of it is all it may use.
	f.memoryEvents(t, "oom_kill 0\n")
	f.driver.startCountingMemoryKills(ctx, box.Key)
	f.memoryEvents(t, "oom_kill 1\n")
	if stop, stopped := f.driver.StoppedForMemory(ctx, box); !stopped || stop != (sandbox.MemoryStop{UsedMB: 2048, GuaranteedMB: 2048}) {
		t.Fatalf("stopped %v %+v", stopped, stop)
	}

	if err := os.WriteFile(filepath.Join(f.state, "update-fails"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := f.driver.GiveMemory(ctx, box, beside(4000)); err == nil || !strings.Contains(err.Error(), "sizing app service postgres") {
		t.Fatalf("error %v", err)
	}
}

func (f fixture) memoryEvents(t *testing.T, events string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(f.state, "memory-events"), []byte(events), 0o644); err != nil {
		t.Fatal(err)
	}
}

// runService leaves a service of the fixture's ticket running, as a start of it would.
func (f fixture) runService(t *testing.T, name, image string) {
	t.Helper()
	container := serviceContainer("formbricks-SY-1", name)
	services, err := os.OpenFile(filepath.Join(f.state, "services"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		t.Fatal(err)
	}
	defer services.Close()
	if _, err := services.WriteString(container + "\n"); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(f.state, "svc-"+container), []byte(name+" "+image+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
}

// A run that may use 3,942 MB: its idle postgres and redis take what they use of it and room to grow, not their limits.
func TestIdleServicesLeaveTheSandboxWhatTheyDoNotUse(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	box, err := f.driver.Create(ctx, reservingSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	f.runService(t, "postgres", "postgres:16")
	f.runService(t, "redis", "redis:latest")
	f.serviceMemoryUse(t, "postgres", 80)
	f.serviceMemoryUse(t, "redis", 5)
	f.memoryUse(t, "2147483648\ninactive_file 0\n")

	f.heldAt(t, box, 3942, "3345m")

	// Services near their limits hold them, and so do any whose growth would take more than the margin from what the
	// host keeps free.
	f.serviceMemoryUse(t, "postgres", 500)
	f.serviceMemoryUse(t, "redis", 400)
	f.heldAt(t, box, 3942, "2918m")
	f.runService(t, "search", "redis:latest")
	f.serviceMemoryUse(t, "postgres", 80)
	f.serviceMemoryUse(t, "redis", 5)
	f.serviceMemoryUse(t, "search", 5)
	f.heldAt(t, box, 3942, "2918m")
}

func TestTheAgentSocketSaysWhatIsGuaranteedAndHowManyRunsShareTheMemory(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	box, err := f.driver.Create(ctx, reservingSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	if err := f.driver.GiveMemory(ctx, box, beside(3000)); err != nil {
		t.Fatal(err)
	}
	recorder := httptest.NewRecorder()
	f.driver.agentServers[box.Key].ServeHTTP(recorder, httptest.NewRequest(http.MethodGet, uisession.MemoryPath, nil))
	if recorder.Code != http.StatusOK || recorder.Body.String() != "{\"going_runs\":2,\"guaranteed_mb\":2048}\n" {
		t.Fatalf("answered %d %q", recorder.Code, recorder.Body.String())
	}
}

// heldAt gives box mostMB at most beside one other run, and wants its container given sandboxMemory of it.
func (f fixture) heldAt(t *testing.T, box sandbox.Sandbox, mostMB int, sandboxMemory string) {
	t.Helper()
	if err := f.driver.GiveMemory(context.Background(), box, beside(mostMB)); err != nil {
		t.Fatal(err)
	}
	updates := f.linesStarting(t, "update ")
	if last := updates[len(updates)-1]; !strings.Contains(last, " --memory "+sandboxMemory+" ") || !strings.HasSuffix(last, containerName(box.Key)) {
		t.Fatalf("the sandbox was held with %q, want %s", last, sandboxMemory)
	}
}

func (f fixture) serviceMemoryUse(t *testing.T, name string, usedMB int) {
	t.Helper()
	file := filepath.Join(f.state, "memory-use-"+serviceContainer("formbricks-SY-1", name))
	if err := os.WriteFile(file, []byte(strconv.Itoa(usedMB<<20)+"\ninactive_file 0\n"), 0o644); err != nil {
		t.Fatal(err)
	}
}

// controlGroup makes the control group of container (the whole group's, when empty), which uses usedMB beside 1 GiB of files
// and caches the system drops when asked, and answers its folder.
func (f fixture) controlGroup(t *testing.T, container string, usedMB int) string {
	t.Helper()
	folder := filepath.Join(f.driver.ControlGroups, "symphonyruns.slice")
	if container != "" {
		folder = filepath.Join(folder, "docker-id-"+container+".scope")
	}
	if err := os.MkdirAll(folder, 0o755); err != nil {
		t.Fatal(err)
	}
	for name, content := range map[string]string{
		"memory.current":   strconv.Itoa((usedMB+1024)<<20) + "\n",
		"memory.stat":      "anon 1\nfile 5\ninactive_file 536870912\nactive_file 268435456\nslab_reclaimable 268435456\n",
		"memory.max":       "max\n",
		"memory.events":    "high 0\n",
		"memory.oom.group": "0\n",
	} {
		if err := os.WriteFile(filepath.Join(folder, name), []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return folder
}

func readFile(t *testing.T, path ...string) string {
	t.Helper()
	content, err := os.ReadFile(filepath.Join(path...))
	if err != nil {
		t.Fatal(err)
	}
	return string(content)
}

func (f fixture) set(t *testing.T, name, content string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(f.state, name), []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

const sandboxContainer = "symphony-sbx-formbricks-SY-1"

func TestTheRunsAreHeldTogetherToTheRoomAndSlowedShortOfItOnlyWhenSeveralGo(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	f.controlGroup(t, "", 0)
	for going := 1; going <= 3; going++ {
		if err := f.driver.HoldTogether(ctx, sandbox.ShareRoom(7895, 2048, going)); err != nil && !errors.Is(err, errors.ErrUnsupported) {
			t.Fatal(err)
		}
	}
	want := "start symphonyruns.slice\n" +
		"set-property --runtime symphonyruns.slice MemoryMax=7895M MemoryHigh=infinity MemoryLow=2048M MemorySwapMax=0\n" +
		"start symphonyruns.slice\n" +
		"set-property --runtime symphonyruns.slice MemoryMax=7895M MemoryHigh=7639M MemoryLow=4096M MemorySwapMax=0\n" +
		"start symphonyruns.slice\n" +
		"set-property --runtime symphonyruns.slice MemoryMax=7895M MemoryHigh=7639M MemoryLow=6144M MemorySwapMax=0\n"
	if told := readFile(t, f.state, "systemctl"); told != want {
		t.Fatalf("told %s", told)
	}
	f.set(t, "no-systemd", "")
	if err := f.driver.HoldTogether(ctx, sandbox.ShareRoom(7895, 2048, 1)); err == nil || !strings.Contains(err.Error(), "not been booted with systemd") {
		t.Fatalf("error %v", err)
	}
}

// A sandbox made before the group holds the ticket's session: it is made again, in the group, only with a new image.
func TestASandboxOutsideTheGroupIsKeptWithMemoryOfItsOwnUntilItIsNextMade(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	box, err := f.driver.Create(ctx, parsedSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	if create := f.linesStarting(t, "create ")[0]; strings.Contains(create, "--cgroup-parent") || strings.Contains(create, "--oom-score-adj") {
		t.Fatalf("a run that shares nothing was put in the group: %s", create)
	}
	spec := reservingSpec(t)
	hasOwn := func(arriving *sandbox.Spec) bool {
		t.Helper()
		own, err := f.driver.HasOwnMemory(ctx, box, arriving)
		if err != nil {
			t.Fatal(err)
		}
		return own
	}
	if !hasOwn(&spec) || !hasOwn(nil) {
		t.Fatal("a sandbox outside the group shares its memory")
	}
	if _, err := f.driver.Create(ctx, spec); err != nil {
		t.Fatal(err)
	}
	if creates, removed := f.linesStarting(t, "create "), f.linesStarting(t, "rm "); len(creates) != 1 || len(removed) != 0 {
		t.Fatalf("created %q, removed %q", creates, removed)
	}
	services, _ := f.driver.heldServices(box.Key)
	if args := strings.Join(services.runArgs(uisession.Service{Name: "redis", Image: "redis:7"}, spec.Limits), " "); strings.Contains(args, "--cgroup-parent") {
		t.Fatalf("its service is in the group: %s", args)
	}

	spec.Image += "-next"
	if hasOwn(&spec) || !hasOwn(nil) {
		t.Fatal("a sandbox about to be made again is taken to stay")
	}
	if _, err := f.driver.Create(ctx, spec); err != nil {
		t.Fatal(err)
	}
	if creates := f.linesStarting(t, "create "); len(creates) != 2 || !strings.Contains(creates[1], " --cgroup-parent symphonyruns.slice --oom-score-adj 500 ") {
		t.Fatalf("created %q", creates)
	}
	if hasOwn(nil) {
		t.Fatal("a sandbox in the group is taken to have memory of its own")
	}
	services, _ = f.driver.heldServices(box.Key)
	if args := strings.Join(services.runArgs(uisession.Service{Name: "file-storage", Image: "versity/versitygw:v1.12.0"}, spec.Limits), " "); !strings.Contains(args, "--cgroup-parent symphonyruns.slice") {
		t.Fatalf("its service is not in the group: %s", args)
	}
}

func TestASandboxEndsWholeForMemoryOnlyBesideOtherRuns(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	folder := f.controlGroup(t, sandboxContainer, 100)
	spec := reservingSpec(t)
	spec.Limits.SharedBy = 2
	box, err := f.driver.Create(ctx, spec)
	if err != nil {
		t.Fatal(err)
	}
	if whole := readFile(t, folder, "memory.oom.group"); whole != "1" {
		t.Fatalf("made beside another run with %q", whole)
	}
	if err := f.driver.GiveMemory(ctx, box, sandbox.MemoryShare{GuaranteedMB: 2048, MostMB: 8000, SharedBy: 1}); err != nil {
		t.Fatal(err)
	}
	if whole := readFile(t, folder, "memory.oom.group"); whole != "0" {
		t.Fatalf("alone with %q", whole)
	}
	if err := f.driver.GiveMemory(ctx, box, beside(5952)); err != nil {
		t.Fatal(err)
	}
	if whole := readFile(t, folder, "memory.oom.group"); whole != "1" {
		t.Fatalf("beside another run with %q", whole)
	}
}

func TestWhatTheRunsUseLeavesOutTheFilesTheSystemDrops(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	if _, read := f.driver.UsedTogetherMB(); read {
		t.Fatal("read with no group")
	}
	f.controlGroup(t, "", 7000)
	f.controlGroup(t, sandboxContainer, 3000)
	f.controlGroup(t, "postgres", 200)
	f.controlGroup(t, "other", 1500)
	if usedMB, read := f.driver.UsedTogetherMB(); !read || usedMB != 7000 {
		t.Fatalf("used together %d %v", usedMB, read)
	}
	f.set(t, "running", "formbricks-SY-1 id-"+sandboxContainer+"\nformbricks-SY-1 id-postgres\nformbricks-SY-2 id-other\n")
	used, err := f.driver.UsedByRunMB(ctx)
	if err != nil || len(used) != 2 || used["formbricks-SY-1"] != 3200 || used["formbricks-SY-2"] != 1500 {
		t.Fatalf("used %v %v", used, err)
	}
	if err := os.Remove(filepath.Join(f.state, "running")); err != nil {
		t.Fatal(err)
	}
	if _, err := f.driver.UsedByRunMB(ctx); err == nil {
		t.Fatal("a list Docker did not give was read")
	}
}

func TestARunStoppedForMemoryIsTakenToItsGuaranteeAndItsServicesGo(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	if _, err := f.driver.StopForMemory(ctx, sandbox.Sandbox{Key: "formbricks-SY-1"}, 5000); err == nil {
		t.Fatal("a sandbox this agent did not set up was stopped")
	}
	box, err := f.driver.Create(ctx, reservingSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := f.driver.StopForMemory(ctx, box, 5000); err == nil {
		t.Fatal("a sandbox with no control group was stopped")
	}
	if _, stopped := f.driver.StoppedForMemory(ctx, box); stopped {
		t.Fatal("a stop that failed is told")
	}
	f.runService(t, "postgres", "postgres:16")
	folder := f.controlGroup(t, sandboxContainer, 4800)
	f.set(t, "container-"+sandboxContainer, "exited")
	if stopped, err := f.driver.StopForMemory(ctx, box, 5000); err != nil || !stopped {
		t.Fatalf("stopped %v %v", stopped, err)
	}
	// Its services use 200 of the 2048 MB guaranteed.
	if most, whole := readFile(t, folder, "memory.max"), readFile(t, folder, "memory.oom.group"); most != strconv.Itoa(1848<<20) || whole != "1" {
		t.Fatalf("limited to %s, whole %s", most, whole)
	}
	if removed := f.linesStarting(t, "rm "); len(removed) != 1 || !strings.Contains(removed[0], "symphony-svc-formbricks-SY-1-postgres") {
		t.Fatalf("removed %q", removed)
	}
	if stop, stopped := f.driver.StoppedForMemory(ctx, box); !stopped || stop != (sandbox.MemoryStop{UsedMB: 5000, GuaranteedMB: 2048}) {
		t.Fatalf("stopped %v %+v", stopped, stop)
	}
}

func TestARunThatGaveItsMemoryBackGoesOn(t *testing.T) {
	f := setup(t)
	f.driver.StopWait = time.Millisecond
	ctx := context.Background()
	box, err := f.driver.Create(ctx, reservingSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	f.controlGroup(t, sandboxContainer, 4800)
	if stopped, err := f.driver.StopForMemory(ctx, box, 4800); err != nil || stopped {
		t.Fatalf("stopped %v %v", stopped, err)
	}
	if updates := f.linesStarting(t, "update "); len(updates) != 1 || !strings.Contains(updates[0], " --memory 8000m ") {
		t.Fatalf("updates %q", updates)
	}
	if _, stopped := f.driver.StoppedForMemory(ctx, box); stopped {
		t.Fatal("a run that goes on is told stopped")
	}
}

// A run that used the whole room before the agent chose is ended by the system.
func TestASandboxTheSystemEndedWholeIsToldWithTheRoomItUsed(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	box, err := f.driver.Create(ctx, reservingSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	f.set(t, "container-"+sandboxContainer, "exited")
	if _, stopped := f.driver.StoppedForMemory(ctx, box); stopped {
		t.Fatal("a sandbox that ended otherwise is told stopped for memory")
	}
	f.set(t, "oom-killed-"+sandboxContainer, "")
	if stop, stopped := f.driver.StoppedForMemory(ctx, box); !stopped || stop != (sandbox.MemoryStop{UsedMB: 8000, GuaranteedMB: 2048}) {
		t.Fatalf("stopped %v %+v", stopped, stop)
	}
}
