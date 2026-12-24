package jobvm

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

const greetJobVM = NamePrefix + "greet"

// listedVMs are the Mac's job VMs as its report has them.
func listedVMs(t *testing.T, m *Machine) []manifest.MacosVM {
	t.Helper()
	vms, err := m.MacosVMs(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	return vms
}

func onlyVM(t *testing.T, m *Machine) manifest.MacosVM {
	t.Helper()
	vms := listedVMs(t, m)
	if len(vms) != 1 {
		t.Fatalf("listed %+v", vms)
	}
	return vms[0]
}

// A job VM is listed from the moment it is made until it is gone, with what it was made with, and the Mac's report is woken
// at each step. The next agent knows as much.
func TestAJobVMIsListedAsItStands(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	at := time.Date(2026, 12, 24, 2, 49, 10, 0, time.UTC)
	m.Now = func() time.Time { return at }
	var changes atomic.Int32
	m.Changed = func() { changes.Add(1) }
	if vms := listedVMs(t, m); vms == nil || len(vms) != 0 {
		t.Fatalf("with none: %#v", vms)
	}
	want := manifest.MacosVM{Name: greetJobVM, Kind: "job", Key: "greet", State: "making", Since: "2026-12-24T02:49:10Z", MadeAt: "2026-12-24T02:49:10Z", CPU: 6, MemoryMB: 4096}

	w.hold, w.holding, w.let = "tart clone", make(chan string), make(chan struct{})
	done := make(chan error, 1)
	go func() { done <- m.Start(context.Background(), start("rnr_1", "greet")) }()
	<-w.holding
	if got := onlyVM(t, m); got != want || changes.Load() != 1 {
		t.Fatalf("while it is made: %+v, %d changes", got, changes.Load())
	}
	w.mu.Lock()
	w.hold = "launchctl bootstrap"
	w.mu.Unlock()
	w.let <- struct{}{}
	<-w.holding
	if got := onlyVM(t, m); got.State != "starting" || got.DiskGB != 81 || changes.Load() != 2 {
		t.Fatalf("while it starts: %+v, %d changes", got, changes.Load())
	}
	close(w.let)
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	want.State, want.DiskGB = "on", 81
	if got := onlyVM(t, m); got != want || changes.Load() != 3 {
		t.Fatalf("once it is on: %+v, %d changes", got, changes.Load())
	}

	next, _ := w.machine(oneSlot)
	next.Dir = m.Dir
	next.Recover(context.Background())
	if got := onlyVM(t, next); got != want || next.vm.made != m.vm.made {
		t.Fatalf("to the next agent: %+v", got)
	}

	w.vm(greetJobVM).state = "stopped"
	want.State, want.Since = "off", ""
	if got := onlyVM(t, m); got != want {
		t.Fatalf("once it stopped by itself: %+v", got)
	}
}

func TestAJobVMOfAnEarlierAgentIsListedWithWhatIsKnown(t *testing.T) {
	w := newWorld(t)
	w.runs(greetJobVM)
	w.runs(NamePrefix + "other")
	m, _ := w.machine(oneSlot)
	if err := writeWhole(m.vmRecordPath(greetJobVM), []byte(`{"repository":"greet","state":"ready","copy":"c"}`)); err != nil {
		t.Fatal(err)
	}
	// Its VM is gone, and the agent has not noticed yet.
	if err := writeWhole(m.vmRecordPath(NamePrefix+"gone"), []byte(`{"repository":"gone","state":"ready","copy":"c"}`)); err != nil {
		t.Fatal(err)
	}
	vms := listedVMs(t, m)
	if len(vms) != 2 || vms[0] != (manifest.MacosVM{Name: greetJobVM, Kind: "job", Key: "greet", State: "on", DiskGB: 81}) || vms[1].Key != "other" {
		t.Fatalf("listed %+v", vms)
	}
}

func TestVMsThatCannotBeReadAreNotListedAsNone(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	w.fail = []string{"tart list"}
	if vms, err := m.MacosVMs(context.Background()); err == nil {
		t.Fatalf("listed %+v", vms)
	}
	if image := m.MacosImage(context.Background()); image.Copy.State != "failed" || !strings.Contains(image.Copy.Failed, "it failed") {
		t.Fatalf("%+v", image)
	}
	w.fail = nil
	if err := errors.Join(os.RemoveAll(m.vmFolder()), os.WriteFile(m.vmFolder(), nil, 0o600)); err != nil {
		t.Fatal(err)
	}
	if vms, err := m.MacosVMs(context.Background()); err == nil {
		t.Fatalf("listed %+v", vms)
	}
}

// A person's deletion takes the job VM it means, once, and no runner; a failed one stays listed with why.
func TestAPersonDeletesAJobVM(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	m.Keep([]string{"greet"}, time.Now())
	made := time.Date(2026, 12, 24, 2, 49, 10, 0, time.UTC)
	m.Now = func() time.Time { return made }
	m.keeping.at = made
	if err := m.Start(context.Background(), start("rnr_1", "greet")); err != nil {
		t.Fatal(err)
	}
	const madeAt = "2026-12-24T02:49:10Z"
	if err := m.Delete("greet", madeAt); err == nil || !strings.Contains(err.Error(), "A GitHub job runs in it") {
		t.Fatalf("with a job in it: %v", err)
	}
	if err := m.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	for _, other := range []struct{ repository, madeAt string }{{"greet", "2026-12-23T00:00:00Z"}, {"other", madeAt}} {
		if err := m.Delete(other.repository, other.madeAt); err != nil || w.vm(greetJobVM) == nil {
			t.Fatalf("%+v: %v", other, err)
		}
	}
	if err := m.Delete("../greet", madeAt); err == nil {
		t.Fatal("no repository's name")
	}
	m.lifecycle.Lock()
	if err := m.Delete("greet", madeAt); err == nil || !strings.Contains(err.Error(), "making or deleting") {
		t.Fatalf("beside another change: %v", err)
	}
	m.lifecycle.Unlock()

	w.mu.Lock()
	w.fail = []string{"tart delete"}
	w.mu.Unlock()
	if err := m.Delete("greet", madeAt); err != nil {
		t.Fatal(err)
	}
	ended := func() { m.lifecycle.Lock(); defer m.lifecycle.Unlock() }
	ended()
	if left := onlyVM(t, m); left.State != "deleting" || !strings.Contains(left.Failed, "it failed") || left.MadeAt != madeAt || m.vm != nil {
		t.Fatalf("after a failure: %+v", left)
	}
	w.mu.Lock()
	w.fail = nil
	w.mu.Unlock()
	if err := m.Delete("greet", madeAt); err != nil {
		t.Fatal(err)
	}
	ended()
	if vms := listedVMs(t, m); len(vms) != 0 || w.vm(greetJobVM) != nil {
		t.Fatalf("left %+v", vms)
	}
	if _, err := os.Stat(filepath.Join(m.Dir, "job-caches", "greet.img")); err != nil {
		t.Fatalf("the cache disk goes with a job VM a person deletes: %v", err)
	}
}

func TestAJobVMTheAgentHasNotFoundAgainIsNotDeleted(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	w.runs(greetJobVM)
	if err := writeWhole(m.vmRecordPath(greetJobVM), []byte(`{"repository":"greet","state":"ready","copy":"c"}`)); err != nil {
		t.Fatal(err)
	}
	if err := m.Delete("greet", ""); err == nil || w.vm(greetJobVM) == nil {
		t.Fatalf("%v", err)
	}
}

// The image is said with what its copy holds: this agent's, or the older one tickets' VMs come from until it is made.
func TestTheMacSaysWhatItsVMsAreMadeFrom(t *testing.T) {
	w := newWorld(t)
	m, _ := w.machine(oneSlot)
	said := func() manifest.MacosImage { return *m.MacosImage(context.Background()) }
	versions := func(copied, macos string) {
		t.Helper()
		if err := writeWhole(m.offeredPath(copied), []byte(`{"xcode":"26.6","macos-version":"`+macos+`"}`)); err != nil {
			t.Fatal(err)
		}
	}
	versions(jobCopy(), "26.2")
	want := manifest.MacosImage{Reference: image, MacosVersion: "26.2", XcodeVersion: "26.6", DiskGB: 81, Copy: manifest.MacosCopy{State: "ready"}}
	if got := said(); got != want {
		t.Fatalf("ready: %+v", got)
	}
	if offered := m.Offered(context.Background()); len(offered) != 1 || offered["xcode"] != "26.6" {
		t.Fatalf("a run is offered %v", offered)
	}

	w.withoutJobCopy()
	if got := said(); got != (manifest.MacosImage{Reference: image, Copy: manifest.MacosCopy{State: "missing"}}) {
		t.Fatalf("with none: %+v", got)
	}
	older := JobCopyPrefix + "older"
	w.vms[older] = &guest{state: "stopped", system: "darwin"}
	versions(older, "26.1")
	want.MacosVersion = "26.1"
	m.copying.making, want.Copy.State = true, "making"
	if got := said(); got != want {
		t.Fatalf("while it is made: %+v", got)
	}
	told := 0
	m.Changed = func() { told++ }
	m.madeJobCopy(errors.New("the disk is full"))
	want.Copy = manifest.MacosCopy{State: "failed", Failed: "the disk is full"}
	if got := said(); got != want || told != 1 {
		t.Fatalf("once it failed: %+v, told %d", got, told)
	}
}
