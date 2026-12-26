// Package ticketvm is a Mac's sandbox driver: a ticket's sandbox is a macOS VM of its own (tart), as it is a container on
// Linux. The rules it holds:
//
//   - the VM is cloned from the copy Copy names, once, and is the ticket's until Remove: its disk holds the workspace;
//   - it runs only while a run of the ticket goes on: Create starts it, and it is shut down once its runner ended. A VM shut
//     down holds disk and no place;
//   - it reaches one thing: this agent's egress proxy on the Mac, which lets it through to the run's allowlist (fenceFlags).
//     The wall is outside the VM, so an administrator in it can't pass it;
//   - no credential of Symphony's goes into it. A run's own variables go in with the runner's start, on the link's stream;
//   - nothing it says is trusted beyond what it is (package guest).
package ticketvm

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/egress"
	"github.com/tonypine/symphony/host_agent/internal/jobvm"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/tart"
	"github.com/tonypine/symphony/host_agent/internal/vmsession"
	"github.com/tonypine/symphony/host_agent/internal/vmusage"
)

const (
	// NamePrefix starts the name of every ticket's VM, and of no other VM.
	NamePrefix = "symphony-ticket-"
	// vmLabel starts the label of the launchd job that runs a ticket's VM on the Mac.
	vmLabel = "com.tonypine.symphony.ticket-vm."
)

// Size is what a ticket's VM has of the Mac.
type Size struct {
	CPUs     int `json:"cpus"`
	MemoryMB int `json:"memory_mb"`
}

// Guest is the driver served in a ticket's VM (guest.Client).
type Guest interface {
	sandbox.Driver
	AwaitRunnerEnd(ctx context.Context, box sandbox.Sandbox) (end sandbox.RunnerEnd, known bool, err error)
	SendRelease(ctx context.Context, name, folder string) error
	OpenSession(ctx context.Context, opening vmsession.Opening) (vmsession.Carried, error)
	Close()
}

// Driver makes and runs the tickets' VMs of a Mac.
type Driver struct {
	Tart, Launchctl string
	// Dir holds the VMs' launchd jobs, tart's logs and the Mac's record of each VM.
	Dir string
	// UID is the person's user id: a VM runs in their session (gui/<uid>), as tart's VMs are the person's.
	UID int
	// Path is the PATH a VM's tart runs with, after the fence's folder (jobvm.FenceFolder).
	Path string
	Run  jobvm.Runner
	// Proxy is the only way out of the VMs; it listens on ProxyPort of each VM's gateway.
	Proxy     *egress.Proxy
	ProxyPort int
	// Copy is the VM a ticket's is cloned from, which stays until done is called, or why there is none yet; Offered is what
	// its clones offer a run, nil while there is none.
	Copy    func(ctx context.Context) (name string, done func(), err error)
	Offered func(ctx context.Context) map[string]string
	// PlacesHere is how many of the Mac's places for macOS VMs tickets may have.
	PlacesHere func(ctx context.Context) (int, error)
	// Place takes one of the Mac's places for the macOS VM vm that starts, or says why there is none. The place is held for the
	// VM until started is called, once the VM runs and counts by itself, or its start failed.
	Place func(ctx context.Context, vm string) (started func(), err error)
	// Size is what a VM made now has; one that is there keeps what it was made with.
	Size func() Size
	// Changed, when set, is told that a VM was made, started, stopped or went: the Mac's report is due.
	Changed func()
	// Usage, when set, reads what each VM uses while it runs.
	Usage *vmusage.Follower
	// FreeDiskGB is the Mac's free disk; a VM is made or started only above DiskFloorGB.
	FreeDiskGB  func() (float64, error)
	DiskFloorGB float64
	// Gateway is the Mac's own address on the network of the VM at address (MacGateway).
	Gateway func(address string) (string, error)
	// Releases is the Mac's cache of runner releases and Claude Codes, a run's sent into its VM.
	Releases string
	// AgentProgram is this agent's own program, which serves in the VM (serve.go), and CABundle the roots a runner trusts;
	// empty when Symphony serves hosts with no CA of its own: the VM's system roots.
	AgentProgram, CABundle string
	// Connect is the client of the VM's server; nil is the one through tart exec.
	Connect func(vm string) Guest
	// StartWithin bounds a VM's start until its guest answers, StopWithin its shutting down before it is turned off.
	// UnusedFor is how long a VM a run was made in waits for its runner.
	StartWithin, StopWithin, UnusedFor, Poll time.Duration
	Log                                      *log.Logger

	mu      sync.Mutex
	tickets map[string]*ticket
}

// ticket is what this agent knows of a ticket's VM.
type ticket struct {
	// life is held by what starts, stops or deletes the VM.
	life sync.Mutex
	// mu guards the rest.
	mu      sync.Mutex
	guest   Guest
	address string
	// use counts the VM's uses, a run's Create and its runner's start each one: the end of an earlier one stops no VM that a
	// later one has.
	use int
	end *sandbox.RunnerEnd
	// ran says a runner started in the VM since it booted: the next one gets a VM that booted anew, with nothing left of it.
	ran bool
	// doing is what goes on with the VM: making, starting or deleting it (manifest.MacosVM.State), "" while nothing does.
	// since is when it began.
	doing, since string
}

// record is what the Mac keeps of a ticket's VM, for the agent that starts next. It holds no secret.
type record struct {
	Allowlist []string `json:"allowlist"`
	// Used says a runner started in the VM once: what a ticket's code left may run in it since.
	Used bool `json:"used"`
	// MadeAt is when the VM was made, Size with what; empty of one an earlier agent made.
	MadeAt string `json:"made_at,omitempty"`
	Size   Size   `json:"size"`
	// State is where the VM last came to, on or off, and Since when (RFC 3339).
	State string `json:"state,omitempty"`
	Since string `json:"since,omitempty"`
	// Failed is why its last start or deletion failed, until one goes through.
	Failed string `json:"failed,omitempty"`
}

// allowlist is what a run's VM reaches: the run's own, and what the VM's program installs from.
func allowlist(spec sandbox.Spec) []string { return append(spec.Allowlist(), egress.VMDownloads...) }

func vmName(key string) string { return NamePrefix + key }

func (d *Driver) ticket(key string) *ticket {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.tickets == nil {
		d.tickets = map[string]*ticket{}
	}
	known := d.tickets[key]
	if known == nil {
		known = &ticket{}
		d.tickets[key] = known
	}
	return known
}

// Create makes the ticket's VM or finds it, starts it when it does not run, lets it reach spec's allowlist and has its
// server make the sandbox in it.
func (d *Driver) Create(ctx context.Context, spec sandbox.Spec) (sandbox.Sandbox, error) {
	box := sandbox.Sandbox{Key: spec.SandboxKey()}
	if err := sandbox.CheckName(box.Key); err != nil {
		return sandbox.Sandbox{}, err
	}
	known, name := d.ticket(box.Key), vmName(box.Key)
	known.life.Lock()
	defer known.life.Unlock()
	use := known.nextUse()
	state, err := d.vmState(ctx, name)
	if err != nil {
		return box, err
	}
	before := record{MadeAt: timeNow(), Size: d.Size()}
	if state != sandbox.StateMissing {
		// With no record to say so, it was used.
		if before, err = d.kept(name); err != nil {
			before = record{Used: true}
		}
	}
	used := before.Used
	before.Allowlist = allowlist(spec)
	if err := d.keep(name, before); err != nil {
		return box, err
	}
	if state == sandbox.StateRunning && known.hasEndedRunner() {
		d.turnOff(ctx, known, name)
		if state, err = d.vmState(ctx, name); err != nil {
			return box, err
		}
	}
	if state != sandbox.StateRunning {
		if err := d.start(ctx, known, name, state == sandbox.StateMissing); err != nil {
			d.came(known, name, manifest.MacosVMOff, err)
			return box, err
		}
		d.came(known, name, manifest.MacosVMOn, nil)
	}
	readying := allowlist(spec)
	if !used {
		// Nothing of the ticket's ever ran in the VM: its runtimes may come from any public host.
		readying = append(readying, egress.AnyHost)
	}
	err = d.open(ctx, known, name, readying)
	if err == nil {
		_, err = known.connection().Create(ctx, spec)
	}
	if err == nil {
		d.Proxy.Allow(known.at(), allowlist(spec))
	}
	if err != nil {
		// A VM that ran already may hold the runner of a run that goes on: its own end shuts it down.
		if state != sandbox.StateRunning {
			d.turnOff(context.WithoutCancel(ctx), known, name)
			d.came(known, name, manifest.MacosVMOff, err)
		}
		return box, err
	}
	time.AfterFunc(d.UnusedFor, func() { d.turnOffUnused(known, box, use) })
	return box, nil
}

// Capabilities are what a ticket's VM offers a run: known with no VM running.
func (d *Driver) Capabilities() map[string]string { return d.Offered(context.Background()) }

// Places is how many tickets' VMs may run at once: none while there is no copy to clone one from.
func (d *Driver) Places(ctx context.Context) (int, error) {
	if d.Offered(ctx) == nil {
		return 0, nil
	}
	return d.PlacesHere(ctx)
}

// hasEndedRunner says a runner ran in the VM since it booted, and ended.
func (t *ticket) hasEndedRunner() bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.ran && t.end != nil
}

func (t *ticket) at() string {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.address
}

func (t *ticket) nextUse() int {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.use++
	return t.use
}

func (t *ticket) isUse(use int) bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.use == use
}

// turnOffUnused shuts down the VM that use left with no runner, unless it was used since or a runner runs in it.
func (d *Driver) turnOffUnused(known *ticket, box sandbox.Sandbox, use int) {
	known.life.Lock()
	defer known.life.Unlock()
	guest := known.connection()
	if guest == nil || !known.isUse(use) {
		return
	}
	ctx := context.Background()
	if state, err := guest.Health(ctx, box); err == nil && state == sandbox.StateRunning {
		return
	}
	d.Log.Printf("ticket VM %s is shut down: no runner started in it", vmName(box.Key))
	d.turnOff(ctx, known, vmName(box.Key))
}

// start clones the VM when it is new and gives it its size, and has tart run it behind the fence.
func (d *Driver) start(ctx context.Context, known *ticket, name string, isNew bool) error {
	free, err := d.FreeDiskGB()
	if err != nil {
		return fmt.Errorf("this Mac's free disk could not be read: %w", err)
	}
	if free < d.DiskFloorGB {
		return fmt.Errorf("this Mac has %.0f GB of free disk, and a ticket's VM starts with %.0f GB or more", free, d.DiskFloorGB)
	}
	started, err := d.Place(ctx, name)
	if err != nil {
		return err
	}
	defer started()
	if isNew {
		d.begin(known, manifest.MacosVMMaking)
		if err := d.clone(ctx, name); err != nil {
			return err
		}
	}
	d.begin(known, manifest.MacosVMStarting)
	// Set at each start: a making cut short after the clone left the VM with the copy's own size.
	kept, err := d.kept(name)
	if err != nil {
		return fmt.Errorf("what this Mac keeps of the ticket's VM could not be read: %w", err)
	}
	if size := kept.Size; size != (Size{}) {
		if _, err := d.Run.Run(ctx, nil, d.Tart, "set", name, "--cpu", strconv.Itoa(size.CPUs), "--memory", strconv.Itoa(size.MemoryMB)); err != nil {
			return fmt.Errorf("the ticket's VM could not be sized: %w", err)
		}
	}
	if err := d.writeJob(name); err != nil {
		return err
	}
	// The job of an earlier start is loaded still, its VM ended.
	_, _ = d.Run.Run(ctx, nil, d.Launchctl, "bootout", d.domain()+"/"+vmLabel+name)
	if _, err := d.Run.Run(ctx, nil, d.Launchctl, "bootstrap", d.domain(), d.jobPath(name)); err != nil {
		return fmt.Errorf("the ticket's VM could not be started: %w", err)
	}
	if err := d.await(ctx, d.StartWithin, func() error {
		_, err := d.Run.Run(ctx, nil, d.Tart, "exec", name, "/usr/bin/true")
		return err
	}); err != nil {
		d.stopNow(context.WithoutCancel(ctx), name)
		return fmt.Errorf("the ticket's VM did not answer within %s: %w; tart run said: %s", d.StartWithin, err, d.runSaid(name))
	}
	return nil
}

func (d *Driver) clone(ctx context.Context, name string) error {
	from, done, err := d.Copy(ctx)
	if err != nil {
		return err
	}
	defer done()
	if _, err := d.Run.Run(ctx, nil, d.Tart, "clone", from, name); err != nil {
		return fmt.Errorf("the ticket's VM could not be cloned: %w", err)
	}
	return nil
}

// open lets the running VM name out to allowlist through the proxy, and connects to its server.
func (d *Driver) open(ctx context.Context, known *ticket, name string, allowlist []string) error {
	address, err := d.addressOf(ctx, name)
	if err != nil {
		return err
	}
	gateway, err := d.Gateway(address)
	if err != nil {
		return err
	}
	proxy := net.JoinHostPort(gateway, strconv.Itoa(d.ProxyPort))
	if _, err := d.Proxy.Listen(proxy); err != nil {
		return fmt.Errorf("the ticket's way out could not be opened: %w", err)
	}
	known.mu.Lock()
	before := known.address
	known.address = address
	if known.guest == nil {
		known.guest = d.connect(name)
	}
	known.mu.Unlock()
	if before != "" && before != address {
		d.Proxy.Forget(before)
	}
	d.Proxy.Allow(address, allowlist)
	if err := d.serve(ctx, name, "http://"+proxy); err != nil {
		return fmt.Errorf("the ticket's VM could not be readied: %w", err)
	}
	if d.Usage != nil {
		d.Usage.Follow(vmusage.VM{Name: name, Kind: manifest.MacosVMForTicket}, d.Tart, "exec", name, "/usr/bin/sudo", "-n", guestProgram, vmusage.ReadCommand)
	}
	return nil
}

// addressOf is the address the Mac gave VM name, from the Mac's own leases: the fence lets the VM send from no other.
func (d *Driver) addressOf(ctx context.Context, name string) (string, error) {
	said, err := d.Run.Run(ctx, nil, d.Tart, "ip", name, "--wait", "30")
	if err != nil {
		return "", fmt.Errorf("the ticket's VM has no address: %w", err)
	}
	address := net.ParseIP(strings.TrimSpace(said)).To4()
	if address == nil {
		return "", fmt.Errorf("the ticket's VM has no address: tart said %.60q", said)
	}
	return address.String(), nil
}

// MacGateway is the Mac's own address on the network that holds address: a VM's gateway.
func MacGateway(address string) (string, error) {
	addresses, err := net.InterfaceAddrs()
	if err != nil {
		return "", err
	}
	vm := net.ParseIP(address)
	for _, own := range addresses {
		if network, ok := own.(*net.IPNet); ok && network.IP.To4() != nil && !network.IP.IsLoopback() && network.Contains(vm) {
			return network.IP.String(), nil
		}
	}
	return "", fmt.Errorf("this Mac has no address on the network of the VM at %s", address)
}

func (t *ticket) connection() Guest {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.guest
}

var errNotRunning = errors.New("the ticket's VM does not run")

// StartRunner starts the runner in the ticket's VM, which is shut down once the runner ended.
func (d *Driver) StartRunner(ctx context.Context, box sandbox.Sandbox, start sandbox.RunStart) error {
	known := d.ticket(box.Key)
	known.life.Lock()
	defer known.life.Unlock()
	guest := known.connection()
	if guest == nil {
		return errNotRunning
	}
	if err := errors.Join(runnerrelease.CheckTree(start.RunnerTree), runnerrelease.CheckClaudeCodeVersion(start.ClaudeCodeVersion)); err != nil {
		return err
	}
	for _, release := range []string{start.RunnerTree, runnerrelease.ClaudeCodeFolder(start.ClaudeCodeVersion)} {
		if err := guest.SendRelease(ctx, release, filepath.Join(d.Releases, release)); err != nil {
			return fmt.Errorf("%s could not be put in the ticket's VM: %w", release, err)
		}
	}
	// Said before the runner starts: from then on what the VM holds is the ticket's.
	kept, err := d.kept(vmName(box.Key))
	if err != nil {
		return err
	}
	kept.Used = true
	if err := d.keep(vmName(box.Key), kept); err != nil {
		return err
	}
	if err := guest.StartRunner(ctx, box, start); err != nil {
		return err
	}
	d.watch(known, box, guest, start.Ended)
	return nil
}

// watch waits, beside, for the end of the runner that runs in box now, tells it and shuts the VM down.
func (d *Driver) watch(known *ticket, box sandbox.Sandbox, guest Guest, ended func()) {
	use := known.nextUse()
	known.mu.Lock()
	known.end, known.ran = nil, true
	known.mu.Unlock()
	go func() {
		end := d.awaitEnd(box, guest)
		known.mu.Lock()
		known.end = &end
		known.mu.Unlock()
		d.Log.Printf("ticket VM %s: the runner ended (%s)", vmName(box.Key), end.Status)
		if ended != nil {
			ended()
		}
		known.life.Lock()
		defer known.life.Unlock()
		if known.isUse(use) {
			d.turnOff(context.Background(), known, vmName(box.Key))
		}
	}()
}

// awaitEnd is how the runner in box ended. A VM that no longer runs ended it; one that runs and does not answer is asked
// again.
func (d *Driver) awaitEnd(box sandbox.Sandbox, guest Guest) sandbox.RunnerEnd {
	ctx := context.Background()
	for {
		end, known, err := guest.AwaitRunnerEnd(ctx, box)
		if err == nil && known {
			return end
		}
		state, stateErr := d.vmState(ctx, vmName(box.Key))
		if stateErr == nil && state != sandbox.StateRunning {
			return sandbox.RunnerEnd{Status: "its VM stopped", Output: d.runSaid(vmName(box.Key))}
		}
		if err == nil {
			// The VM's server started again under a live runner and can't know its end: the runner's own socket says it.
			if state, err := guest.Health(ctx, box); err == nil && state != sandbox.StateRunning {
				return sandbox.RunnerEnd{Status: "unknown: the VM's server started again while it ran"}
			}
		}
		time.Sleep(d.Poll)
	}
}

// RunnerEnd is how box's last runner ended, false while it runs.
func (d *Driver) RunnerEnd(box sandbox.Sandbox) (sandbox.RunnerEnd, bool) {
	known := d.ticket(box.Key)
	known.mu.Lock()
	defer known.mu.Unlock()
	if known.end == nil {
		return sandbox.RunnerEnd{}, false
	}
	return *known.end, true
}

// Deliver writes message to the runner's control socket.
func (d *Driver) Deliver(ctx context.Context, box sandbox.Sandbox, message sandbox.ControlMessage) error {
	guest := d.ticket(box.Key).connection()
	if guest == nil {
		return errNotRunning
	}
	return guest.Deliver(ctx, box, message)
}

// OpenSession opens a person's session in box's VM, which must run: its account's shell, or its desktop.
func (d *Driver) OpenSession(ctx context.Context, box sandbox.Sandbox, opening vmsession.Opening) (vmsession.Carried, error) {
	guest := d.ticket(box.Key).connection()
	if guest == nil {
		return nil, errNotRunning
	}
	return guest.OpenSession(ctx, opening)
}

// Stop stops the run; the VM shuts down once its runner ended. A VM that does not run has none to stop.
func (d *Driver) Stop(ctx context.Context, box sandbox.Sandbox) error {
	guest := d.ticket(box.Key).connection()
	if guest == nil {
		return nil
	}
	return guest.Stop(ctx, box)
}

// Health is missing with no VM, stopped with one that does not run, else what the VM's server says.
func (d *Driver) Health(ctx context.Context, box sandbox.Sandbox) (sandbox.State, error) {
	if err := sandbox.CheckName(box.Key); err != nil {
		return "", err
	}
	state, err := d.vmState(ctx, vmName(box.Key))
	if err != nil || state != sandbox.StateRunning {
		return state, err
	}
	guest := d.ticket(box.Key).connection()
	if guest == nil {
		return sandbox.StateIdle, nil
	}
	return guest.Health(ctx, box)
}

// Remove deletes the ticket's VM with all it holds, and what the Mac keeps of it, the record last: until the VM is gone,
// the record says it is there.
func (d *Driver) Remove(ctx context.Context, box sandbox.Sandbox) error {
	if err := sandbox.CheckName(box.Key); err != nil {
		return err
	}
	known, name := d.ticket(box.Key), vmName(box.Key)
	if guest := known.connection(); guest != nil {
		_ = guest.Deliver(ctx, box, sandbox.ControlMessage{Type: sandbox.ControlCancel})
	}
	known.life.Lock()
	defer known.life.Unlock()
	d.begin(known, manifest.MacosVMDeleting)
	if err := d.delete(ctx, known, name); err != nil {
		d.came(known, name, manifest.MacosVMOff, err)
		return err
	}
	d.came(known, name, "", nil)
	return nil
}

func (d *Driver) delete(ctx context.Context, known *ticket, name string) error {
	d.close(known, name)
	d.stopNow(ctx, name)
	state, err := d.vmState(ctx, name)
	if err != nil {
		return err
	}
	if state != sandbox.StateMissing {
		if _, err := d.Run.Run(ctx, nil, d.Tart, "delete", name); err != nil {
			return fmt.Errorf("the ticket's VM could not be deleted: %w", err)
		}
	}
	for _, path := range []string{d.jobPath(name), d.logPath(name), d.recordPath(name)} {
		if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
	}
	return nil
}

// close takes the VM's way out away, forgets its server and ends the reading of what it uses.
func (d *Driver) close(known *ticket, name string) {
	if d.Usage != nil {
		d.Usage.Leave(vmusage.VM{Name: name, Kind: manifest.MacosVMForTicket})
	}
	known.mu.Lock()
	guest, address := known.guest, known.address
	known.guest, known.address, known.ran = nil, "", false
	known.mu.Unlock()
	if guest != nil {
		guest.Close()
	}
	if address != "" {
		d.Proxy.Forget(address)
	}
}

// turnOff shuts the VM down, so its disk is whole for the next run; one that does not within StopWithin is stopped.
func (d *Driver) turnOff(ctx context.Context, known *ticket, name string) {
	d.close(known, name)
	// The guest goes away under the command: its error says nothing.
	_, _ = d.Run.Run(ctx, nil, d.Tart, "exec", name, "/usr/bin/sudo", "-n", "/sbin/shutdown", "-h", "now")
	if err := d.await(ctx, d.StopWithin, func() error {
		state, err := d.vmState(ctx, name)
		if err == nil && state == sandbox.StateRunning {
			err = errors.New("it still runs")
		}
		return err
	}); err != nil {
		d.Log.Printf("ticket VM %s did not shut down within %s and is stopped: %v", name, d.StopWithin, err)
	}
	d.stopNow(ctx, name)
	d.came(known, name, manifest.MacosVMOff, nil)
}

func (d *Driver) stopNow(ctx context.Context, name string) {
	_, _ = d.Run.Run(ctx, nil, d.Tart, "stop", name)
	_, _ = d.Run.Run(ctx, nil, d.Launchctl, "bootout", d.domain()+"/"+vmLabel+name)
}

// Recover takes on the tickets' VMs the agent before this one left running: each gets its way out again, as the proxy went
// with that agent, and is watched while its runner runs. ended is told a runner's end. One with no runner, or that can't
// be reached, is shut down.
func (d *Driver) Recover(ctx context.Context, ended func()) error {
	vms, err := d.vms(ctx)
	if err != nil {
		return err
	}
	for name, state := range vms {
		key, ours := strings.CutPrefix(name, NamePrefix)
		if !ours || state != "running" {
			continue
		}
		box, known := sandbox.Sandbox{Key: key}, d.ticket(key)
		if err := d.takeOn(ctx, known, box, ended); err != nil {
			d.Log.Printf("ticket VM %s is shut down: %v", name, err)
			known.life.Lock()
			d.turnOff(ctx, known, name)
			known.life.Unlock()
		}
	}
	return nil
}

func (d *Driver) takeOn(ctx context.Context, known *ticket, box sandbox.Sandbox, ended func()) error {
	known.life.Lock()
	defer known.life.Unlock()
	name := vmName(box.Key)
	kept, err := d.kept(name)
	if err != nil {
		return fmt.Errorf("what it may reach is not known: %w", err)
	}
	if err := d.open(ctx, known, name, kept.Allowlist); err != nil {
		return err
	}
	guest := known.connection()
	state, err := guest.Health(ctx, box)
	if err != nil {
		return err
	}
	if state != sandbox.StateRunning {
		return errors.New("no runner runs in it")
	}
	d.came(known, name, manifest.MacosVMOn, nil)
	d.watch(known, box, guest, ended)
	return nil
}

func (d *Driver) await(ctx context.Context, within time.Duration, done func() error) error {
	deadline := time.Now().Add(within)
	for {
		err := done()
		if err == nil {
			return nil
		}
		if ctx.Err() != nil || !time.Now().Before(deadline) {
			return err
		}
		time.Sleep(d.Poll)
	}
}

// vmState is missing, stopped or running.
func (d *Driver) vmState(ctx context.Context, name string) (sandbox.State, error) {
	vms, err := d.vms(ctx)
	if err != nil {
		return "", err
	}
	switch state, there := vms[name]; {
	case !there:
		return sandbox.StateMissing, nil
	case state == "running":
		return sandbox.StateRunning, nil
	}
	return sandbox.StateStopped, nil
}

func (d *Driver) vms(ctx context.Context) (map[string]string, error) {
	listed, err := d.listed(ctx)
	if err != nil {
		return nil, err
	}
	states := make(map[string]string, len(listed))
	for _, vm := range listed {
		states[vm.Name] = vm.State
	}
	return states, nil
}

// listedVM is a VM as tart lists it: its state, and what it uses of the disk in GB.
type listedVM struct {
	Name, State string
	Size        int
}

func (d *Driver) listed(ctx context.Context) ([]listedVM, error) {
	said, err := d.Run.Run(ctx, nil, d.Tart, "list", "--source", "local", "--format", "json")
	if err != nil {
		return nil, fmt.Errorf("this Mac's VMs could not be read: %w", err)
	}
	var listed []listedVM
	if err := json.Unmarshal([]byte(strings.TrimSpace(said)), &listed); err != nil {
		return nil, fmt.Errorf("this Mac's VMs could not be read: tart list answered %.200q: %w", said, err)
	}
	return listed, nil
}

func (d *Driver) domain() string                { return "gui/" + strconv.Itoa(d.UID) }
func (d *Driver) jobPath(name string) string    { return filepath.Join(d.Dir, name+".plist") }
func (d *Driver) logPath(name string) string    { return filepath.Join(d.Dir, name+".log") }
func (d *Driver) recordPath(name string) string { return filepath.Join(d.Dir, name+".json") }

// fenceFlags have tart run the VM on softnet's network with everything blocked but the proxy's port on the Mac and the
// Mac's DHCP: the VM resolves no name, as the proxy does it.
func (d *Driver) fenceFlags() []string {
	return []string{"--net-softnet", "--net-softnet-block=out 0.0.0.0/0",
		"--net-softnet-allow=out proto tcp @host port " + strconv.Itoa(d.ProxyPort) + ",out proto udp @host port 67"}
}

func (d *Driver) writeJob(name string) error {
	if err := os.MkdirAll(d.Dir, 0o700); err != nil {
		return err
	}
	if err := os.Remove(d.logPath(name)); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	command := append(append(tart.RunCommand(d.Tart), d.fenceFlags()...), name)
	path := jobvm.FenceFolder
	if d.Path != "" {
		path += ":" + d.Path
	}
	job := jobvm.LaunchdJob{Label: vmLabel + name, Command: command, Environment: map[string]string{"PATH": path}, Log: d.logPath(name)}
	return os.WriteFile(d.jobPath(name), []byte(job.Plist()), 0o600)
}

// runSaid is the end of what tart said as it ran VM name.
func (d *Driver) runSaid(name string) string {
	return strings.TrimSpace(jobvm.EndOfFile(d.logPath(name), 1500))
}

func (d *Driver) keep(name string, kept record) error {
	data, err := json.Marshal(kept)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(d.Dir, 0o700); err != nil {
		return err
	}
	// Whole or not at all: a report reads it beside.
	if err := os.WriteFile(d.recordPath(name)+".new", data, 0o600); err != nil {
		return err
	}
	return os.Rename(d.recordPath(name)+".new", d.recordPath(name))
}

func (d *Driver) kept(name string) (record, error) {
	var kept record
	data, err := os.ReadFile(d.recordPath(name))
	if err != nil {
		return kept, err
	}
	return kept, json.Unmarshal(data, &kept)
}
