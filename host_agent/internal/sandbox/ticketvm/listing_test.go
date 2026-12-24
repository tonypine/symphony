//go:build unix

package ticketvm

import (
	"context"
	"os"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

func listedVMs(t *testing.T, d *Driver) []manifest.MacosVM {
	t.Helper()
	vms, err := d.MacosVMs(ctx)
	if err != nil {
		t.Fatal(err)
	}
	return vms
}

func onlyVM(t *testing.T, d *Driver) manifest.MacosVM {
	t.Helper()
	vms := listedVMs(t, d)
	if len(vms) != 1 {
		t.Fatalf("listed %+v", vms)
	}
	return vms[0]
}

// A ticket's VM is listed from its making to its deletion, keeps the size it was made with when the template changes, and
// the Mac's report is woken at each step. A VM made after the change has the new size.
func TestATicketsVMIsListedAsItStandsAndKeepsItsSize(t *testing.T) {
	m := newMac(t)
	dir := t.TempDir()
	d := m.agent(dir)
	var changes atomic.Int32
	d.Changed = func() { changes.Add(1) }
	if vms := listedVMs(t, d); vms == nil || len(vms) != 0 {
		t.Fatalf("with none: %#v", vms)
	}
	d.Copy = func(context.Context) (string, func(), error) {
		vms := listedVMs(t, d)
		if vm := vms[len(vms)-1]; vm.State != "making" || vm.Since == "" || vm.MadeAt == "" || vm.CPU != d.Size().CPUs || vm.MemoryMB != d.Size().MemoryMB {
			t.Errorf("while it is made: %+v", vm)
		}
		return "copy", func() {}, nil
	}
	box, err := d.Create(ctx, specOf("1", "example.com"))
	if err != nil {
		t.Fatal(err)
	}
	on := onlyVM(t, d)
	if on.Name != greet1 || on.Kind != "ticket" || on.Key != "greet-1" || on.State != "on" || on.Since == "" || on.MadeAt == "" || on.Failed != "" || changes.Load() != 3 {
		t.Fatalf("once it is on: %+v, %d changes", on, changes.Load())
	}

	d.Size = func() Size { return Size{CPUs: 4, MemoryMB: 12288} }
	if err := d.StartRunner(ctx, box, started(nil)); err != nil {
		t.Fatal(err)
	}
	m.server(greet1).endRunner()
	// The VM is off a moment before the driver kept when it came to be.
	eventually(t, "it is off, and since when", func() bool { off := onlyVM(t, d); return off.State == "off" && off.Since != "" })
	if off := onlyVM(t, d); off.CPU != 6 || off.MadeAt != on.MadeAt {
		t.Fatalf("once it is off: %+v", off)
	}
	if _, err := d.Create(ctx, specOf("1", "example.com")); err != nil {
		t.Fatal(err)
	}
	if _, err := d.Create(ctx, specOf("2", "example.com")); err != nil {
		t.Fatal(err)
	}
	vms := listedVMs(t, d)
	if len(vms) != 2 || vms[0].CPU != 6 || vms[0].MemoryMB != 8192 || vms[1].CPU != 4 || vms[1].MemoryMB != 12288 ||
		m.ran("tart set "+greet1+" --cpu 6 --memory 8192") != 2 || m.ran("tart set "+NamePrefix+"greet-2 --cpu 4 --memory 12288") != 1 {
		t.Fatalf("after the change: %+v", vms)
	}
	// The next agent knows as much.
	if next := listedVMs(t, m.agent(dir)); len(next) != 2 || next[0] != vms[0] {
		t.Fatalf("to the next agent: %+v", next)
	}

	m.mu.Lock()
	m.fail = "tart delete"
	m.mu.Unlock()
	if err := d.Remove(ctx, box); err == nil {
		t.Fatal("deleted")
	}
	if left := listedVMs(t, d)[0]; left.State != "off" || !strings.Contains(left.Failed, "could not be deleted") {
		t.Fatalf("after a failure: %+v", left)
	}
	m.mu.Lock()
	m.fail = ""
	m.mu.Unlock()
	before := changes.Load()
	if err := d.Remove(ctx, box); err != nil {
		t.Fatal(err)
	}
	if left := onlyVM(t, d); left.Key != "greet-2" || changes.Load() != before+2 {
		t.Fatalf("left %+v, %d changes", left, changes.Load()-before)
	}
}

func TestAStartThatFailedIsSaidOfTheVMUntilOneGoesThrough(t *testing.T) {
	m := newMac(t)
	d := m.agent(t.TempDir())
	box, err := d.Create(ctx, specOf("1", "example.com"))
	if err != nil {
		t.Fatal(err)
	}
	d.turnOff(ctx, d.ticket(box.Key), greet1)
	m.server(greet1).fails = os.ErrPermission
	if _, err := d.Create(ctx, specOf("1", "example.com")); err == nil {
		t.Fatal("started")
	}
	if vm := onlyVM(t, d); vm.State != "off" || vm.Failed != os.ErrPermission.Error() {
		t.Fatalf("after a failure: %+v", vm)
	}
	m.server(greet1).fails = nil
	if _, err := d.Create(ctx, specOf("1", "example.com")); err != nil {
		t.Fatal(err)
	}
	if vm := onlyVM(t, d); vm.State != "on" || vm.Failed != "" {
		t.Fatalf("once it started: %+v", vm)
	}
}

// A VM an earlier agent made keeps the size tart has it at, and is listed with what is known of it.
func TestATicketsVMOfAnEarlierAgentKeepsItsSize(t *testing.T) {
	m := newMac(t)
	d := m.agent(t.TempDir())
	m.vms[greet1] = "stopped"
	if err := os.WriteFile(d.recordPath(greet1), []byte(`{"allowlist":["example.com"],"used":true}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if vm := onlyVM(t, d); vm != (manifest.MacosVM{Name: greet1, Kind: "ticket", Key: "greet-1", State: "off"}) {
		t.Fatalf("listed %+v", vm)
	}
	if _, err := d.Create(ctx, specOf("1", "example.com")); err != nil || m.ran("tart set") != 0 {
		t.Fatalf("%v, set %d times", err, m.ran("tart set"))
	}
	if vm := onlyVM(t, d); vm.State != "on" || vm.Since == "" || vm.CPU != 0 || vm.MadeAt != "" {
		t.Fatalf("listed %+v", vm)
	}
	m.fail = "tart list"
	if vms, err := d.MacosVMs(ctx); err == nil {
		t.Fatalf("listed %+v", vms)
	}
}
