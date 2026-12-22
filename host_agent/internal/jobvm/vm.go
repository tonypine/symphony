package jobvm

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// fenceFlags have tart run the VM on softnet's network, which keeps it off the Mac (and so off every port the Mac
// serves, Symphony's and the host VMs' among them) and lets it reach the internet, the Mac's DNS and DHCP.
var fenceFlags = []string{
	"--net-softnet",
	"--net-softnet-block=out @host",
	"--net-softnet-allow=out proto udp @host port 53,out proto tcp @host port 53,out proto udp @host port 67",
}

// vmFolder holds the job VMs' launchd jobs and tart's logs.
func (m *Machine) vmFolder() string { return filepath.Join(m.Dir, "job-vms") }

func (m *Machine) label(name string) string { return vmLabel + name }
func (m *Machine) jobPath(name string) string {
	return filepath.Join(m.vmFolder(), name+".plist")
}
func (m *Machine) runLog(name string) string { return filepath.Join(m.vmFolder(), name+".log") }
func (m *Machine) domain() string            { return "gui/" + strconv.Itoa(m.UID) }

// ensureVM is repository's job VM, made when there is none. Another repository's VM refuses it: the engine places so
// that this does not happen, and a Mac runs one job VM at a time. A spent VM of the repository (a removal left a process
// in it) is waited for while a runner of it is left, deleted then, and a new one made.
func (m *Machine) ensureVM(ctx context.Context, repository string) (*jobVM, error) {
	for {
		if !m.lifecycle.TryLock() {
			if m.waiting != nil {
				m.waiting("the job VM's making or deletion")
			}
			m.lifecycle.Lock()
		}
		m.mu.Lock()
		vm, changed := m.vm, m.changes()
		emptied := vm != nil && m.goes(vm) != ""
		m.mu.Unlock()
		switch {
		case vm != nil && vm.repository != repository:
			m.lifecycle.Unlock()
			return nil, fmt.Errorf("%s's jobs hold this Mac's job VM.", vm.repository)
		case vm != nil && !vm.spent:
			m.lifecycle.Unlock()
			return vm, nil
		case vm != nil && !emptied:
			m.lifecycle.Unlock()
			if err := m.waitFor(ctx, "the end of the job VM a removal left a process in", changed); err != nil {
				return nil, err
			}
			continue
		case vm != nil:
			m.mu.Lock()
			m.vm = nil
			m.notify()
			m.mu.Unlock()
			if err := m.destroy(context.WithoutCancel(ctx), vm.name); err != nil {
				m.lifecycle.Unlock()
				return nil, fmt.Errorf("The job VM %s, which a removal left a process in, could not be deleted: %w", vm.name, err)
			}
		}
		vm, err := m.makeVM(ctx, repository)
		if err == nil {
			m.mu.Lock()
			m.vm = vm
			m.mu.Unlock()
		}
		m.lifecycle.Unlock()
		return vm, err
	}
}

// fits is nil when settings are within what this Mac has: its cores, and its memory less what it keeps for itself.
func (m *Machine) fits(settings Settings) error {
	if m.MacCores != nil {
		if cores := m.MacCores(); cores > 0 && settings.CPUs > cores {
			return fmt.Errorf("This Mac has %d cores; its job VM is set to %d: change it in Settings › Infrastructure.", cores, settings.CPUs)
		}
	}
	if m.MacMemoryMB != nil {
		if memory := m.MacMemoryMB(); memory > 0 && settings.MemoryMB > memory-macKeepsMB {
			return fmt.Errorf("This Mac has %d MB of memory and keeps %d MB for itself; its job VM is set to %d MB: change it in Settings › Infrastructure.",
				memory, macKeepsMB, settings.MemoryMB)
		}
	}
	return nil
}

// makeVM clones the job copy (jobcopy.go) into repository's job VM, sizes it, runs it behind the fence with the
// repository's cache disk and waits until it is ready (readyVM). Everything else a job VM has, the job copy has: nothing
// is set in it at its start. One that fails after the clone is deleted.
func (m *Machine) makeVM(ctx context.Context, repository string) (vm *jobVM, err error) {
	name := NamePrefix + repository
	vms, err := m.localVMs(ctx)
	if err != nil {
		return nil, fmt.Errorf("This Mac's VMs could not be read: %w", err)
	}
	if err := m.jobCopyReady(vms); err != nil {
		return nil, err
	}
	settings := m.settings()
	if err := m.fits(settings); err != nil {
		return nil, err
	}
	disk, err := m.ensureCacheDisk(ctx, repository, settings.CacheGB)
	if err != nil {
		return nil, err
	}
	if _, err := m.Run.Run(ctx, nil, m.Tart, "clone", m.jobCopyName(), name); err != nil {
		return nil, fmt.Errorf("The job VM could not be cloned from the job copy: %w", err)
	}
	defer func() {
		if err != nil {
			err = m.deleteFailed(context.WithoutCancel(ctx), name, err)
		}
	}()
	// Not ready until it passed its checks: an agent started again meanwhile deletes it.
	if err := m.writeVMRecord(name, vmRecord{Repository: repository}); err != nil {
		return nil, err
	}
	if _, err := m.Run.Run(ctx, nil, m.Tart, "set", name, "--cpu", strconv.Itoa(settings.CPUs), "--memory", strconv.Itoa(settings.MemoryMB)); err != nil {
		return nil, fmt.Errorf("The job VM's size could not be set: %w", err)
	}
	if err := m.writeJob(name, disk); err != nil {
		return nil, err
	}
	// A job of this name that an earlier VM left loaded, its VM gone, would refuse the load.
	_, _ = m.Run.Run(ctx, nil, m.Launchctl, "bootout", m.domain()+"/"+m.label(name))
	if _, err := m.Run.Run(ctx, nil, m.Launchctl, "bootstrap", m.domain(), m.jobPath(name)); err != nil {
		return nil, fmt.Errorf("The job VM could not be started: %w", err)
	}
	vm = &jobVM{name: name, repository: repository}
	if err := m.readyVM(ctx, vm); err != nil {
		return nil, err
	}
	if err := m.writeVMRecord(name, vmRecord{Repository: repository, Ready: true}); err != nil {
		return nil, err
	}
	return vm, nil
}

// deleteFailed deletes job VM name, which failure left unready; failure is kept, and says so.
func (m *Machine) deleteFailed(ctx context.Context, name string, failure error) error {
	if err := m.destroy(ctx, name); err != nil {
		return fmt.Errorf("%w (and the job VM could not be deleted: %w)", failure, err)
	}
	return fmt.Errorf("%w (the job VM was deleted)", failure)
}

// readyVM waits for the job VM's guest, for its desktop user at the desktop (the job copy logs it in at boot) and for
// its cache disk, gives the cache disk to the desktop user, and checks the fence, once, before any runner starts.
func (m *Machine) readyVM(ctx context.Context, vm *jobVM) error {
	if err := m.awaitGuest(ctx, vm.name, m.GuestWait); err != nil {
		return err
	}
	uid, err := m.desktopUID(ctx, vm.name)
	if err != nil {
		return err
	}
	vm.uid = uid
	if err := m.awaitInGuest(ctx, vm.name, DesktopUser+" at its desktop", "/usr/bin/sudo", "-n", "/bin/launchctl", "print", "gui/"+vm.uid); err != nil {
		return err
	}
	if err := m.awaitInGuest(ctx, vm.name, "its cache disk at "+CacheVolume, "/bin/test", "-d", CacheVolume); err != nil {
		return err
	}
	if _, err := m.asRoot(ctx, vm.name, nil, cacheScript, "cache", DesktopUser, CacheVolume); err != nil {
		return fmt.Errorf("The job VM's cache disk could not be given to %s: %w", DesktopUser, err)
	}
	return m.checkFence(ctx, vm.name)
}

// desktopUID is DesktopUser's uid in job VM name, checked as the number it must be: it goes into launchd's domain names.
func (m *Machine) desktopUID(ctx context.Context, name string) (string, error) {
	said, err := m.inGuest(ctx, name, "/usr/bin/id", "-u", DesktopUser)
	if err != nil {
		return "", fmt.Errorf("The job VM has no user %s: %w", DesktopUser, err)
	}
	uid, err := strconv.Atoi(strings.TrimSpace(said))
	if err != nil || uid < 1 || uid > 1<<31-1 {
		return "", fmt.Errorf("The job VM gave %s's uid as %q, which is no uid.", DesktopUser, tail(said, 40))
	}
	return strconv.Itoa(uid), nil
}

// cacheScript gives the cache disk's root to the user ($1, the disk at $2) and makes its shared cache: each slot's work
// folder the runner's job makes beside it.
const cacheScript = `set -eu
chown "$1" "$2"
mkdir -p "$2/ci-cache" "$2/tools"
chown "$1" "$2/ci-cache" "$2/tools"`

// writeJob writes the launchd job that runs VM name: tart behind the fence, with disk when it is not "", its PATH
// starting at FenceFolder. It is not kept alive, and in no folder launchd loads at login: a VM that stopped is deleted.
// tart takes a disk's options after a colon (`tart run --help`: --disk <path[:options]>), so a path with one is refused.
func (m *Machine) writeJob(name, disk string) error {
	if strings.Contains(disk, ":") {
		return fmt.Errorf("the cache disk's path %q has a colon, which tart reads as the start of its options", disk)
	}
	if err := os.MkdirAll(m.vmFolder(), 0o700); err != nil {
		return fmt.Errorf("the job VMs' folder: %w", err)
	}
	// What an earlier VM of the name had tart say is not this one's.
	if err := removeIfThere(m.runLog(name)); err != nil {
		return fmt.Errorf("the job VM's log: %w", err)
	}
	command := append([]string{m.Tart, "run", "--no-graphics"}, fenceFlags...)
	if disk != "" {
		command = append(command, "--disk", disk)
	}
	command = append(command, name)
	path := FenceFolder
	if m.Path != "" {
		path += ":" + m.Path
	}
	if err := os.WriteFile(m.jobPath(name), []byte(launchdJob(m.label(name), command, map[string]string{"PATH": path}, m.runLog(name), "")), 0o600); err != nil {
		return fmt.Errorf("the job VM's launchd job: %w", err)
	}
	return nil
}

// stop stops job VM name: its launchd job, and tart's VM should it still run. Either may have nothing to stop.
func (m *Machine) stop(ctx context.Context, name string) {
	_, _ = m.Run.Run(ctx, nil, m.Launchctl, "bootout", m.domain()+"/"+m.label(name))
	_, _ = m.Run.Run(ctx, nil, m.Tart, "stop", name)
}

// destroy stops and deletes job VM name, its launchd job and the Mac's record of it.
func (m *Machine) destroy(ctx context.Context, name string) error {
	m.stop(ctx, name)
	vms, err := m.localVMs(ctx)
	if err != nil {
		return err
	}
	if _, there := vms[name]; there {
		if _, err := m.Run.Run(ctx, nil, m.Tart, "delete", name); err != nil {
			return err
		}
	}
	if err := os.Remove(m.jobPath(name)); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return removeIfThere(m.vmRecordPath(name))
}

// fenceScript tries, from the VM, its default gateway (the Mac) on the port given ($1), as root and as user $2 (the one
// jobs run as), every other address of the Mac ($3 on) as that user, and GitHub as that user: the Mac must answer at none,
// GitHub must answer the user. Root is tried too because an administrator's job can become it. Each try says
// "<who> <what> reached|blocked"; the Mac's addresses are tried at once, each bounded.
const fenceScript = `port=$1 user=$2
shift 2
gateway=$(/sbin/route -n get default 2>&1 | /usr/bin/awk '/gateway:/ {print $2}')
if [ -z "$gateway" ]; then echo "no gateway"; exit 0; fi
echo "gateway $gateway"
if /usr/bin/nc -z -G 3 -w 3 "$gateway" "$port" > /dev/null 2>&1; then echo "root mac reached"; else echo "root mac blocked"; fi
if /usr/bin/sudo -n -u "$user" /usr/bin/nc -z -G 3 -w 3 "$gateway" "$port" > /dev/null 2>&1; then echo "user mac reached"; else echo "user mac blocked"; fi
for address in "$@"; do
  [ "$address" = "$gateway" ] && continue
  { if /usr/bin/sudo -n -u "$user" /usr/bin/nc -z -G 3 -w 3 "$address" "$port" > /dev/null 2>&1; then echo "user $address reached"; else echo "user $address blocked"; fi; } &
done
wait
if /usr/bin/sudo -n -u "$user" /usr/bin/nc -z -G 5 -w 5 github.com 443 > /dev/null 2>&1; then echo "user github reached"; else echo "user github blocked"; fi`

// checkFence shows, from inside job VM name, that its fence holds: as the user jobs run as, it reaches github.com:443, and
// neither that user nor root reaches the Mac at its gateway, nor that user at any other address of the Mac's own
// (Addresses), on a port the Mac opens on all its addresses for the check.
func (m *Machine) checkFence(ctx context.Context, name string) error {
	var addresses []string
	if m.Addresses != nil {
		found, err := m.Addresses()
		if err != nil {
			return fmt.Errorf("The job VM's fence could not be checked: %w", err)
		}
		for _, address := range found {
			if !isIPv4(address) {
				return fmt.Errorf("The job VM's fence could not be checked: this Mac's address %q is no IPv4 address.", address)
			}
			addresses = append(addresses, address)
		}
	}
	listener, err := m.Listen("tcp", "0.0.0.0:0")
	if err != nil {
		return fmt.Errorf("The job VM's fence could not be checked: this Mac could not open a port: %w", err)
	}
	defer listener.Close()
	go func() {
		for {
			connection, err := listener.Accept()
			if err != nil {
				return
			}
			connection.Close()
		}
	}()
	port := listener.Addr().(*net.TCPAddr).Port
	said, err := m.inGuest(ctx, name, append([]string{"/bin/sh", "-c", fenceScript, "fence", strconv.Itoa(port), DesktopUser}, addresses...)...)
	if err != nil {
		return fmt.Errorf("The job VM's fence could not be checked: %w", err)
	}
	gateway := ""
	tries := map[string]bool{}
	for _, line := range strings.Split(said, "\n") {
		line = strings.TrimSpace(line)
		if found, ok := strings.CutPrefix(line, "gateway "); ok && isIPv4(found) {
			gateway = found
		}
		tries[line] = true
	}
	switch {
	case gateway == "":
		return fmt.Errorf("The job VM's fence could not be checked: it has no default gateway (%q).", tail(said, 200))
	case !tries["root mac blocked"]:
		return fmt.Errorf("The job VM reached this Mac at %s port %d as root: its network fence does not hold.", gateway, port)
	case !tries["user mac blocked"]:
		return fmt.Errorf("The job VM reached this Mac at %s port %d as %s: its network fence does not hold.", gateway, port, DesktopUser)
	}
	for _, address := range addresses {
		switch {
		case address == gateway, tries["user "+address+" blocked"]:
		case tries["user "+address+" reached"]:
			return fmt.Errorf("The job VM reached this Mac at %s port %d as %s: its network fence does not hold.", address, port, DesktopUser)
		default:
			return fmt.Errorf("The job VM's fence could not be checked at this Mac's address %s: the check said nothing of it.", address)
		}
	}
	if !tries["user github reached"] {
		return fmt.Errorf("The job VM could not reach github.com on port 443 as %s, the user its jobs run as.", DesktopUser)
	}
	return nil
}

// awaitGuest waits until job VM name's guest runs a command, at most wait.
func (m *Machine) awaitGuest(ctx context.Context, name string, wait time.Duration) error {
	deadline := time.Now().Add(wait)
	for {
		_, err := m.inGuest(ctx, name, "/usr/bin/true")
		if err == nil {
			return nil
		}
		if !time.Now().Before(deadline) || ctx.Err() != nil {
			return fmt.Errorf("The job VM's guest did not answer within %s: %w%s", wait, err, m.runSaid(name))
		}
		m.Sleep(m.Poll)
	}
}

// awaitInGuest waits until command succeeds in job VM name, at most GuestWait; what names what it waits for.
func (m *Machine) awaitInGuest(ctx context.Context, name, what string, command ...string) error {
	deadline := time.Now().Add(m.GuestWait)
	for {
		_, err := m.inGuest(ctx, name, command...)
		if err == nil {
			return nil
		}
		if !time.Now().Before(deadline) || ctx.Err() != nil {
			return fmt.Errorf("The job VM did not have %s within %s: %w", what, m.GuestWait, err)
		}
		m.Sleep(m.Poll)
	}
}

// runSaid is the end of what tart said as it ran job VM name, for an error.
func (m *Machine) runSaid(name string) string {
	data, err := os.ReadFile(m.runLog(name))
	if err != nil || strings.TrimSpace(string(data)) == "" {
		return ""
	}
	return "; tart run said: " + tail(string(data), 1500)
}

// inGuest runs a short command in job VM name, at most AnswerWithin, as the user `tart exec` runs as.
func (m *Machine) inGuest(ctx context.Context, name string, command ...string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, m.AnswerWithin)
	defer cancel()
	return m.Run.Run(ctx, nil, m.Tart, append([]string{"exec", name}, command...)...)
}

// asRoot runs script as root in job VM name, called what, with args, and stdin on its standard input when not nil.
func (m *Machine) asRoot(ctx context.Context, name string, stdin io.Reader, script, what string, args ...string) (string, error) {
	argv := append([]string{"exec"}, name)
	if stdin != nil {
		argv = []string{"exec", "-i", name}
	}
	argv = append(argv, "/usr/bin/sudo", "-n", "/bin/sh", "-c", script, what)
	argv = append(argv, args...)
	if stdin == nil {
		ctx, cancel := context.WithTimeout(ctx, m.AnswerWithin)
		defer cancel()
		return m.Run.Run(ctx, nil, m.Tart, argv...)
	}
	return m.Run.Run(ctx, stdin, m.Tart, argv...)
}

// recover finds, once, the job VMs and runners an earlier agent left: a job VM the Mac's own record says passed its checks
// and whose guest answers within RecoverWait is taken on, with the runners the Mac recorded in it; any other is deleted,
// and its runners reported ended, with why.
func (m *Machine) recover(ctx context.Context) {
	m.recovery.Do(func() {
		m.lifecycle.Lock()
		defer m.lifecycle.Unlock()
		if err := m.recoverLeftovers(ctx); err != nil {
			m.logf("what an earlier agent left of the job VMs could not be read: %v", err)
		}
		if err := m.removeHalfMadeCopy(ctx); err != nil {
			m.logf("the job copy an earlier agent left half made could not be removed: %v", err)
		}
	})
}

// Recover finds what an earlier agent left (recover), at the machine agent's start and before its first report: each job
// VM an earlier agent left gets RecoverWait to answer. ctx is the agent's life: the job copy is made in it.
func (m *Machine) Recover(ctx context.Context) {
	m.copying.mu.Lock()
	m.background = ctx
	m.copying.mu.Unlock()
	m.recover(ctx)
}

func (m *Machine) recoverLeftovers(ctx context.Context) error {
	records, err := m.readRecords()
	if err != nil {
		return err
	}
	vms, err := m.localVMs(ctx)
	if err != nil {
		return err
	}
	lost := map[string]string{}
	var taken *jobVM
	for name, state := range vms {
		repository, isJobVM := strings.CutPrefix(name, NamePrefix)
		if !isJobVM {
			continue
		}
		why := ""
		if kept, found := m.readVMRecord(name); !found || !kept.Ready || kept.Repository != repository {
			why = "Its job VM had not passed its checks when the agent started again; it was deleted."
		} else if taken != nil {
			why = "Another job VM was there when the agent started again; it was deleted."
		} else if state != "running" {
			why = "Its job VM had stopped when the agent started again; it was deleted."
		} else if err := m.awaitGuest(ctx, name, m.RecoverWait); err != nil {
			why = "Its job VM did not answer when the agent started again; it was deleted: " + err.Error()
		} else {
			vm := &jobVM{name: name, repository: repository}
			if err := m.takeOn(ctx, vm, records); err != nil {
				why = "Its job VM could not be read when the agent started again; it was deleted: " + err.Error()
			} else {
				taken = vm
				continue
			}
		}
		for id, kept := range records {
			if kept.Repository == repository {
				lost[id] = why
			}
		}
		if err := m.destroy(ctx, name); err != nil {
			m.logf("the job VM %s an earlier agent left could not be deleted: %v", name, err)
		} else {
			m.logf("deleted the job VM %s an earlier agent left: %s", name, why)
		}
	}
	for id, kept := range records {
		if _, said := lost[id]; !said && (taken == nil || kept.Repository != taken.repository) {
			lost[id] = "Its job VM was gone when the agent started again."
		}
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	m.vm, m.lost = taken, lost
	for id, kept := range records {
		if m.runners == nil {
			m.runners = map[string]record{}
		}
		m.runners[id] = kept
	}
	return nil
}

// takeOn reads job VM vm, which an earlier agent left running and the Mac's record says passed its checks: its desktop
// user, and nothing else of it. The runners taken on are those the Mac recorded in it; every other folder of its runners'
// is removed, never read: a job may have made it.
func (m *Machine) takeOn(ctx context.Context, vm *jobVM, records map[string]record) error {
	uid, err := m.desktopUID(ctx, vm.name)
	if err != nil {
		return err
	}
	vm.uid = uid
	ids := []string{}
	for id, kept := range records {
		if kept.Repository == vm.repository && kept.Slot > 0 {
			ids = append(ids, id)
		}
	}
	if _, err := m.asRoot(ctx, vm.name, nil, unrecordedScript, "unrecorded", append([]string{vm.jobs()}, ids...)...); err != nil {
		return fmt.Errorf("the runners the Mac never recorded could not be removed: %w", err)
	}
	return nil
}

// unrecordedScript removes, as root, every folder of symphony-jobs folder $1's runners that is none of $2 on, the runners
// the Mac recorded. The names are the VM's own and stay in it.
const unrecordedScript = `jobs=$1
shift
cd "$jobs/runners" 2> /dev/null || exit 0
for found in * .[!.]*; do
  [ -e "$found" ] || [ -L "$found" ] || continue
  recorded=no
  for id in "$@"; do [ "$found" = "$id" ] && recorded=yes; done
  [ "$recorded" = yes ] || rm -rf -- "./$found"
done`
