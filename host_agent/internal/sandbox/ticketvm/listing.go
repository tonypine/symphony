package ticketvm

import (
	"context"
	"errors"
	"os"
	"slices"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

func timeNow() string { return time.Now().UTC().Format(time.RFC3339) }

// begin says what goes on with the ticket's VM from now on (ticket.doing), until it came to something.
func (d *Driver) begin(known *ticket, doing string) {
	known.mu.Lock()
	known.doing, known.since = doing, timeNow()
	known.mu.Unlock()
	d.tellChanged()
}

// came keeps where VM name came to, on or off, and why what went on with it failed; "" for one that is gone. The caller
// holds the ticket's life.
func (d *Driver) came(known *ticket, name, state string, failure error) {
	if state != "" {
		kept, err := d.kept(name)
		if err == nil {
			if kept.State != state {
				kept.State, kept.Since = state, timeNow()
			}
			if kept.Failed = ""; failure != nil {
				kept.Failed = failure.Error()
			}
			err = d.keep(name, kept)
		}
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			d.Log.Printf("what this Mac keeps of ticket VM %s: %v", name, err)
		}
	}
	known.mu.Lock()
	known.doing, known.since = "", ""
	known.mu.Unlock()
	d.tellChanged()
}

func (d *Driver) tellChanged() {
	if d.Changed != nil {
		d.Changed()
	}
}

// MacosVMs are the tickets' VMs of the Mac as they stand, by name, one being made among them. What a VM made by an earlier
// agent was made with, and since when it stands so, is left out.
func (d *Driver) MacosVMs(ctx context.Context) ([]manifest.MacosVM, error) {
	listed, err := d.listed(ctx)
	if err != nil {
		return nil, err
	}
	vms := map[string]listedVM{}
	for _, vm := range listed {
		if strings.HasPrefix(vm.Name, NamePrefix) {
			vms[vm.Name] = vm
		}
	}
	d.mu.Lock()
	for key, known := range d.tickets {
		if _, there := vms[vmName(key)]; !there && known.isMade() {
			vms[vmName(key)] = listedVM{Name: vmName(key)}
		}
	}
	d.mu.Unlock()
	found := []manifest.MacosVM{}
	for name, vm := range vms {
		found = append(found, d.macosVM(name, vm))
	}
	slices.SortFunc(found, func(one, other manifest.MacosVM) int { return strings.Compare(one.Name, other.Name) })
	return found, nil
}

// isMade is whether the ticket's VM is being made now.
func (t *ticket) isMade() bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.doing == manifest.MacosVMMaking
}

func (d *Driver) macosVM(name string, listed listedVM) manifest.MacosVM {
	key := strings.TrimPrefix(name, NamePrefix)
	kept, _ := d.kept(name)
	vm := manifest.MacosVM{Name: name, Kind: manifest.MacosVMForTicket, Key: key, State: manifest.MacosVMOff, MadeAt: kept.MadeAt,
		CPU: kept.Size.CPUs, MemoryMB: kept.Size.MemoryMB, DiskGB: listed.Size, Failed: kept.Failed}
	if listed.State == "running" {
		vm.State = manifest.MacosVMOn
	}
	if vm.State == kept.State {
		vm.Since = kept.Since
	}
	known := d.ticket(key)
	known.mu.Lock()
	defer known.mu.Unlock()
	if known.doing != "" {
		vm.State, vm.Since = known.doing, known.since
	}
	return vm
}
