package docker

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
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

func TestASandboxNeedsWhatItAndItsServicesUseAndAMarginNeverLessThanItsReserve(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	if _, read := f.driver.MemoryNeededMB(ctx, sandbox.Sandbox{Key: "formbricks-SY-1"}); read {
		t.Fatal("a sandbox this agent did not set up was read")
	}
	box, err := f.driver.Create(ctx, reservingSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	if _, read := f.driver.MemoryNeededMB(ctx, box); read {
		t.Fatal("a sandbox whose memory can't be read was read")
	}
	f.memoryUse(t, "not a number\n")
	if _, read := f.driver.MemoryNeededMB(ctx, box); read {
		t.Fatal("a use that is no number was read")
	}

	// 3 GiB held, 1 GiB of it files the system drops when asked: 2048 MB used, and the margin.
	f.memoryUse(t, "3221225472\nanon 2147483648\ninactive_file 1073741824\nactive_file 0\n")
	if needed, read := f.driver.MemoryNeededMB(ctx, box); !read || needed != 2048+memoryMarginMB {
		t.Fatalf("needed %d %v", needed, read)
	}
	// A sandbox that uses little keeps its reserve.
	f.memoryUse(t, "104857600\ninactive_file 0\n")
	if needed, read := f.driver.MemoryNeededMB(ctx, box); !read || needed != 2048 {
		t.Fatalf("needed %d %v", needed, read)
	}
	// The services it runs hold their parts beside it.
	f.memoryUse(t, "3221225472\ninactive_file 1073741824\n")
	f.runService(t, "postgres", "postgres:16")
	if needed, read := f.driver.MemoryNeededMB(ctx, box); !read || needed != 2048+512+memoryMarginMB {
		t.Fatalf("needed with a service %d %v", needed, read)
	}
}

func TestASandboxIsHeldToAnotherPartOfTheMemoryWithItsServices(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	if err := f.driver.HoldMemory(ctx, sandbox.Sandbox{Key: "formbricks-SY-1"}, 3000); err == nil || err.Error() != "sandbox formbricks-SY-1 is not one this agent set up" {
		t.Fatalf("error %v", err)
	}
	box, err := f.driver.Create(ctx, reservingSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	if err := f.driver.HoldMemory(ctx, box, 3000); err != nil {
		t.Fatal(err)
	}
	if updates := f.linesStarting(t, "update "); len(updates) != 1 || updates[0] != "update --cpus 6 --memory 3000m --memory-swap 3000m --memory-reservation 2048m symphony-sbx-formbricks-SY-1" {
		t.Fatalf("updates %q", updates)
	}

	// With a service, the service keeps its part and the sandbox has the rest; a part under the reserve is all reserved.
	f.runService(t, "postgres", "postgres:16")
	if err := f.driver.HoldMemory(ctx, box, 1500); err != nil {
		t.Fatal(err)
	}
	updates := f.linesStarting(t, "update ")
	want := []string{
		"update --cpus 0.5 --memory 512m --memory-swap 512m --memory-reservation 512m symphony-svc-formbricks-SY-1-postgres",
		"update --cpus 5.5 --memory 988m --memory-swap 988m --memory-reservation 988m symphony-sbx-formbricks-SY-1",
	}
	if len(updates) != 3 || updates[1] != want[0] || updates[2] != want[1] {
		t.Fatalf("updates %q", updates)
	}

	// What the system kills it at is the part it is held to.
	f.memoryEvents(t, "oom_kill 0\n")
	f.driver.startCountingMemoryKills(ctx, box.Key)
	f.memoryEvents(t, "oom_kill 1\n")
	if at := f.driver.MemoryKilledAt(ctx, box); at != 1500 {
		t.Fatalf("killed at %d", at)
	}

	if err := os.WriteFile(filepath.Join(f.state, "update-fails"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := f.driver.HoldMemory(ctx, box, 4000); err == nil || !strings.Contains(err.Error(), "sizing app service postgres") {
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
	if err := os.WriteFile(filepath.Join(f.state, "services"), []byte(container+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(f.state, "svc-"+container), []byte(name+" "+image+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
}
