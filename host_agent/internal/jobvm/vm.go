package jobvm

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/tart"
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

// ensureVM is repository's job VM, made when there is none. One no runner starts in any more (spent, or cloned from a job
// copy that is no longer this agent's) is waited for while a runner of it is left, deleted then, and a new one made.
//
// The job VM of another repository: a start for repository is Symphony's word that repository holds this Mac now, as
// Symphony counts the Mac free the moment the other's last runner ended. With no runner of the other left in it and none
// starting, it is deleted here and repository's is made; while those left in it all ended or are being removed, the
// start waits for their removal; while one runs or starts, the start is refused: a Mac runs one job VM at a time. One
// that a runner could still start in goes only for a VM that can be made (makeable, without it): when repository's
// cannot, the start says why and the other's stays.
func (m *Machine) ensureVM(ctx context.Context, repository string) (*jobVM, error) {
	for {
		if !m.lifecycle.TryLock() {
			if m.waiting != nil {
				m.waiting("the job VM's making or deletion")
			}
			m.lifecycle.Lock()
		}
		m.retryDeletions(ctx)
		m.mu.Lock()
		vm, changed := m.vm, m.changes()
		var holders []string
		starting, unusable := false, ""
		if vm != nil {
			unusable = vm.unusable()
			for id, kept := range m.runners {
				if kept.in(vm) {
					holders = append(holders, id)
				}
				starting = starting || kept.Repository == vm.repository && kept.Slot == 0 && kept.Lost == ""
			}
		}
		left := m.leftSentence()
		m.mu.Unlock()
		why := ""
		switch {
		case vm == nil:
		case vm.repository != repository && len(holders) == 0 && !starting:
			why = "Symphony started a runner of " + repository + " on this Mac, and none of " + vm.repository + "'s is left"
		case vm.repository != repository:
			m.lifecycle.Unlock()
			held := fmt.Errorf("%s's jobs hold this Mac's job VM.", vm.repository)
			if starting {
				return nil, held
			}
			ended, err := m.awaitingRemoval(ctx, vm, holders)
			if err != nil || ended < len(holders) {
				return nil, held
			}
			if err := m.waitFor(ctx, "the removal of "+vm.repository+"'s ended runners from this Mac's job VM", changed); err != nil {
				return nil, err
			}
			continue
		case unusable == "":
			m.lifecycle.Unlock()
			return vm, nil
		case len(holders) > 0:
			m.lifecycle.Unlock()
			if err := m.waitFor(ctx, "the end of the job VM that takes no new runner ("+unusable+")", changed); err != nil {
				return nil, err
			}
			continue
		default:
			why = unusable + ", and none of its runners is left"
		}
		// No VM is made beside one whose deletion failed.
		if left != nil {
			m.lifecycle.Unlock()
			return nil, left
		}
		if vm != nil && vm.repository != repository && unusable == "" {
			if err := m.makeableWithout(ctx, vm.name); err != nil {
				m.lifecycle.Unlock()
				return nil, err
			}
		}
		if vm != nil {
			m.mu.Lock()
			m.vm = nil
			m.notify()
			m.mu.Unlock()
			m.forgetListed()
			if err := m.discard(context.WithoutCancel(ctx), vm.name, why); err != nil {
				m.lifecycle.Unlock()
				return nil, fmt.Errorf("The job VM %s (%s) could not be deleted, so no other is made; it is tried again at the next look: %w", vm.name, why, err)
			}
			m.logf("deleted the job VM %s: %s", vm.name, why)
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

// makeable is nil when a job VM can be made now among vms, this Mac's VMs: one more macOS VM can start, the job VM named
// except left out of the count ("" for none: the job VM that goes for the one to make), the job copy is there, and the
// job VM's settings fit this Mac. Each refusal is the sentence Ready says of it.
func (m *Machine) makeable(ctx context.Context, vms map[string]string, except string) error {
	full, err := m.twoMacOSRunning(ctx, vms, except)
	if err != nil {
		return fmt.Errorf("This Mac's VMs could not be read: %w", err)
	}
	if full {
		return errTwoMacOSVMs
	}
	if err := m.jobCopyReady(vms); err != nil {
		return err
	}
	return m.fits(m.settings())
}

// makeableWithout is makeable once the job VM named leaving is deleted.
func (m *Machine) makeableWithout(ctx context.Context, leaving string) error {
	vms, err := m.localVMs(ctx)
	if err != nil {
		return fmt.Errorf("This Mac's VMs could not be read: %w", err)
	}
	return m.makeable(ctx, vms, leaving)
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
// is set in it at its start. The Mac's record says making before the clone and ready only once the checks passed; one
// that fails is deleted. A VM of its name that is left is deleted first: none is cloned over it.
func (m *Machine) makeVM(ctx context.Context, repository string) (vm *jobVM, err error) {
	name := NamePrefix + repository
	vms, err := m.localVMs(ctx)
	if err != nil {
		return nil, fmt.Errorf("This Mac's VMs could not be read: %w", err)
	}
	if _, left := vms[name]; left {
		why := "it was left when " + repository + "'s job VM was to be made"
		if err := m.discard(context.WithoutCancel(ctx), name, why); err != nil {
			return nil, fmt.Errorf("A job VM %s is left on this Mac and could not be deleted, so none is made over it: %w", name, err)
		}
		m.logf("deleted the job VM %s: %s", name, why)
		if vms, err = m.localVMs(ctx); err != nil {
			return nil, fmt.Errorf("This Mac's VMs could not be read: %w", err)
		}
	}
	if err := m.makeable(ctx, vms, ""); err != nil {
		return nil, err
	}
	started, err := m.TakePlace(ctx, name)
	if err != nil {
		return nil, err
	}
	defer started()
	settings := m.settings()
	disk, err := m.ensureCacheDisk(ctx, repository, settings.CacheGB)
	if err != nil {
		return nil, err
	}
	now := m.timeNow()
	vm = &jobVM{name: name, repository: repository, copy: m.jobCopyName(), made: making{MadeAt: now, Since: now, CPUs: settings.CPUs, MemoryMB: settings.MemoryMB}}
	// Not ready until it passed its checks: an agent started again meanwhile deletes it.
	if err := m.writeVMRecord(name, vmRecord{Repository: repository, State: stateMaking, Copy: vm.copy, making: vm.made}); err != nil {
		return nil, err
	}
	m.tellChanged()
	defer func() {
		if err != nil {
			vm, err = nil, m.deleteFailed(context.WithoutCancel(ctx), name, err)
		}
	}()
	if _, err := m.Run.Run(ctx, nil, m.Tart, "clone", vm.copy, name); err != nil {
		return nil, fmt.Errorf("The job VM could not be cloned from the job copy: %w", err)
	}
	if _, err := m.Run.Run(ctx, nil, m.Tart, "set", name, "--cpu", strconv.Itoa(settings.CPUs), "--memory", strconv.Itoa(settings.MemoryMB)); err != nil {
		return nil, fmt.Errorf("The job VM's size could not be set: %w", err)
	}
	if err := m.writeJob(name, disk); err != nil {
		return nil, err
	}
	vm.made.Since = m.timeNow()
	if err := m.writeVMRecord(name, vmRecord{Repository: repository, State: stateMaking, Copy: vm.copy, Starting: true, making: vm.made}); err != nil {
		return nil, err
	}
	m.tellChanged()
	// A job of this name that an earlier VM left loaded, its VM gone, would refuse the load.
	_, _ = m.Run.Run(ctx, nil, m.Launchctl, "bootout", m.domain()+"/"+m.label(name))
	if _, err := m.Run.Run(ctx, nil, m.Launchctl, "bootstrap", m.domain(), m.jobPath(name)); err != nil {
		return nil, fmt.Errorf("The job VM could not be started: %w", err)
	}
	if err := m.readyVM(ctx, vm); err != nil {
		return nil, err
	}
	vm.made.Since = m.timeNow()
	if err := m.writeVMRecord(name, vm.record()); err != nil {
		return nil, err
	}
	m.tellChanged()
	m.followUsage(name)
	return vm, nil
}

// deleteFailed deletes job VM name, which failure left unready; failure is kept, and says so.
func (m *Machine) deleteFailed(ctx context.Context, name string, failure error) error {
	if err := m.discard(ctx, name, "its making failed: "+tail(failure.Error(), 300)); err != nil {
		return fmt.Errorf("%w (and the job VM could not be deleted; it is tried again at the next look: %w)", failure, err)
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
	said, err := m.asRoot(ctx, vm.name, nil, cacheScript, "cache", DesktopUser, CacheVolume)
	if err != nil {
		return fmt.Errorf("The job VM's cache disk could not be given to %s: %w", DesktopUser, err)
	}
	if strings.Contains(said, indexedStill) {
		m.logf("%s: %s", vm.name, tail(said, 300))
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

// indexedStill is what cacheScript says when Spotlight could not be kept off the cache disk.
const indexedStill = "Spotlight still indexes the cache disk"

// cacheScript gives the cache disk's root to the user ($1, the disk at $2), makes the tools' folder on it and has
// Spotlight leave it alone: the job copy turns indexing off for its own disks, and the cache disk is attached after
// that, so each build kept on it would be indexed, on the cores the jobs need. A disk indexed still is only slower.
const cacheScript = `set -eu
chown "$1" "$2"
mkdir -p "$2/tools"
chown "$1" "$2/tools"
said=$(mdutil -i off "$2" 2>&1) || echo "` + indexedStill + `: $said"`

// writeJob writes the launchd job that runs VM name: tart behind the fence, with disk when it is not "", its PATH
// starting at FenceFolder, and tart's other options. It is not kept alive, and in no folder launchd loads at login: a VM that stopped is deleted.
// tart takes a disk's options after a colon (`tart run --help`: --disk <path[:options]>), so a path with one is refused.
func (m *Machine) writeJob(name, disk string, options ...string) error {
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
	command := append(tart.RunCommand(m.Tart), fenceFlags...)
	if disk != "" {
		command = append(command, "--disk", disk)
	}
	command = append(append(command, options...), name)
	path := FenceFolder
	if m.Path != "" {
		path += ":" + m.Path
	}
	job := LaunchdJob{Label: m.label(name), Command: command, Environment: map[string]string{"PATH": path}, Log: m.runLog(name)}
	if err := os.WriteFile(m.jobPath(name), []byte(job.Plist()), 0o600); err != nil {
		return fmt.Errorf("the job VM's launchd job: %w", err)
	}
	return nil
}

// stop stops job VM name: its launchd job, and tart's VM should it still run. Either may have nothing to stop.
func (m *Machine) stop(ctx context.Context, name string) {
	_, _ = m.Run.Run(ctx, nil, m.Launchctl, "bootout", m.domain()+"/"+m.label(name))
	_, _ = m.Run.Run(ctx, nil, m.Tart, "stop", name)
}

// destroy stops and deletes VM name, its launchd job and the Mac's record of it, the record last: until all of it is
// gone, the record says what is left to do. The cache disk of a job VM in which a job ran code that was not its
// repository's goes with it: that job could write to it, and the next job VM would run what it left there. The runners
// of any other are remembered as past runners of the repository's (pastPath): Symphony may say so of one of them later.
func (m *Machine) destroy(ctx context.Context, name string) error {
	kept, _ := m.readVMRecord(name)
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
	if kept.Untrusted && repositoryForm.MatchString(kept.Repository) {
		if err := removeIfThere(m.cacheDisk(kept.Repository)); err != nil {
			return fmt.Errorf("the cache disk of %s, which a job whose code was not its repository's could write to: %w", kept.Repository, err)
		}
		if err := m.forgetPast(kept.Repository); err != nil {
			return err
		}
	}
	if err := os.Remove(m.jobPath(name)); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	if !kept.Untrusted && len(kept.Runners) > 0 && repositoryForm.MatchString(kept.Repository) {
		if err := m.remember(kept.Repository, kept.Runners...); err != nil {
			return err
		}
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
	deadline := m.now().Add(wait)
	for {
		_, err := m.inGuest(ctx, name, "/usr/bin/true")
		if err == nil {
			return nil
		}
		if !m.now().Before(deadline) || ctx.Err() != nil {
			return fmt.Errorf("The job VM's guest did not answer within %s: %w%s", wait, err, m.runSaid(name))
		}
		m.Sleep(m.Poll)
	}
}

// awaitInGuest waits until command succeeds in job VM name, at most GuestWait; what names what it waits for.
func (m *Machine) awaitInGuest(ctx context.Context, name, what string, command ...string) error {
	deadline := m.now().Add(m.GuestWait)
	for {
		_, err := m.inGuest(ctx, name, command...)
		if err == nil {
			return nil
		}
		if !m.now().Before(deadline) || ctx.Err() != nil {
			return fmt.Errorf("The job VM did not have %s within %s: %w", what, m.GuestWait, err)
		}
		m.Sleep(m.Poll)
	}
}

// runSaidBytes is how much of the end of tart's run log is read: the log grows for the VM's life.
const runSaidBytes = 4096

// runSaid is the end of what tart said as it ran job VM name, for an error: the end of its log is read, never the whole.
func (m *Machine) runSaid(name string) string {
	said := strings.TrimSpace(EndOfFile(m.runLog(name), runSaidBytes))
	if said == "" {
		return ""
	}
	return "; tart run said: " + tail(said, 1500)
}

// EndOfFile is the last size bytes of the file at path, all of it when it is shorter and "" when it can't be read.
func EndOfFile(path string, size int64) string {
	file, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return ""
	}
	if info.Size() > size {
		if _, err := file.Seek(-size, io.SeekEnd); err != nil {
			return ""
		}
	}
	data, err := io.ReadAll(io.LimitReader(file, size))
	if err != nil {
		return ""
	}
	return string(data)
}

// inGuest runs a short command in job VM name, at most AnswerWithin, as the user `tart exec` runs as.
func (m *Machine) inGuest(ctx context.Context, name string, command ...string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, m.AnswerWithin)
	defer cancel()
	return m.Run.Run(ctx, nil, m.Tart, append([]string{"exec", name}, command...)...)
}

// asRoot runs script as root in job VM name, called what, with args, and stdin on its standard input when not nil. One
// with no standard input has AnswerWithin to end; one with it lasts as long as what it is sent takes, and its caller
// bounds it: a runner's launch by LaunchWithin (Start), the job copy's making by the agent's life.
func (m *Machine) asRoot(ctx context.Context, name string, stdin io.Reader, script, what string, args ...string) (string, error) {
	if stdin == nil {
		return m.asRootWithin(ctx, m.AnswerWithin, name, script, what, args...)
	}
	return m.Run.Run(ctx, stdin, m.Tart, append([]string{"exec", "-i", name}, rootCommand(script, what, args)...)...)
}

// asRootWithin runs script as asRoot does, with no standard input, for at most within.
func (m *Machine) asRootWithin(ctx context.Context, within time.Duration, name, script, what string, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, within)
	defer cancel()
	return m.Run.Run(ctx, nil, m.Tart, append([]string{"exec", name}, rootCommand(script, what, args)...)...)
}

func rootCommand(script, what string, args []string) []string {
	return append([]string{"/usr/bin/sudo", "-n", "/bin/sh", "-c", script, what}, args...)
}

// recover finds the job VMs and runners an earlier agent left, by the Mac's own records of them: a job VM whose record
// says ready or spent and whose guest answers within RecoverWait is taken on as that, with the runners the Mac recorded
// in it; any other is deleted, and its runners reported ended, with why. It is done once it succeeded: one that failed
// is tried again by whoever asks next (Ready, Start, List, Remove, Distrust), which fails meanwhile, saying why, as
// nothing is known of the Mac's job VMs until then.
func (m *Machine) recover(ctx context.Context) error {
	m.mu.Lock()
	done := m.recovered
	m.mu.Unlock()
	if done {
		return nil
	}
	m.lifecycle.Lock()
	defer m.lifecycle.Unlock()
	m.mu.Lock()
	done = m.recovered
	m.mu.Unlock()
	if done {
		return nil
	}
	if err := m.recoverLeftovers(ctx); err != nil {
		return fmt.Errorf("What an earlier agent left of this Mac's job VMs could not be read, and nothing is done with them until it is; it is read again at the next look: %w", err)
	}
	m.mu.Lock()
	m.recovered = true
	m.mu.Unlock()
	// The job copy's making removes what a making left by itself too (MakeJobCopy).
	if err := m.removeHalfMadeCopy(ctx); err != nil {
		m.logf("the job copy an earlier agent left half made could not be removed: %v", err)
	}
	return nil
}

// Recover finds what an earlier agent left (recover), at the machine agent's start and before its first report: each job
// VM an earlier agent left gets RecoverWait to answer. ctx is the agent's life: the job copy is made in it.
func (m *Machine) Recover(ctx context.Context) {
	m.copying.mu.Lock()
	m.background = ctx
	m.copying.mu.Unlock()
	if err := m.recover(ctx); err != nil {
		m.logf("%v", err)
	}
}

func (m *Machine) recoverLeftovers(ctx context.Context) error {
	records, err := m.readRecords()
	if err != nil {
		return err
	}
	vms, err := m.localVMs(ctx)
	if err != nil {
		return fmt.Errorf("this Mac's VMs: %w", err)
	}
	names, err := m.recordedVMs()
	if err != nil {
		return err
	}
	for name := range vms {
		if strings.HasPrefix(name, NamePrefix) && !slices.Contains(names, name) {
			names = append(names, name)
		}
	}
	slices.Sort(names)
	current := m.jobCopyName()
	lost := map[string]string{}
	var taken *jobVM
	for _, name := range names {
		repository := strings.TrimPrefix(name, NamePrefix)
		state, there := vms[name]
		kept, found := m.readVMRecord(name)
		why := ""
		switch {
		case !there:
			why = "Its job VM was gone when the agent started again."
		case !found || kept.Repository != repository || kept.State != stateReady && kept.State != stateSpent && kept.State != stateDeleting:
			why = "Its job VM had not passed its checks when the agent started again; it was deleted."
		case kept.State == stateDeleting:
			why = "Its job VM was being deleted when the agent started again (" + kept.Why + "); it was deleted."
		case taken != nil:
			why = "Another job VM was there when the agent started again; it was deleted."
		case state != "running":
			why = "Its job VM had stopped when the agent started again; it was deleted."
		default:
			if err := m.awaitGuest(ctx, name, m.RecoverWait); err != nil {
				why = "Its job VM did not answer when the agent started again; it was deleted: " + err.Error()
				break
			}
			vm := &jobVM{name: name, repository: repository, copy: kept.Copy, stale: kept.Copy != current, untrusted: kept.Untrusted, had: kept.Runners, made: kept.making}
			if kept.State == stateSpent {
				if vm.spent = kept.Why; vm.spent == "" {
					vm.spent = "the Mac's record says it is spent"
				}
			}
			if err := m.takeOn(ctx, vm, records); err != nil {
				why = "Its job VM could not be read when the agent started again; it was deleted: " + err.Error()
				break
			}
			taken = vm
			m.followUsage(name)
			continue
		}
		for id, runner := range records {
			if runner.Repository == repository && runner.Lost == "" {
				lost[id] = why
			}
		}
		if err := m.discard(ctx, name, why); err != nil {
			m.logf("the job VM %s an earlier agent left could not be deleted; it is tried again at the next look: %v", name, err)
		} else if there {
			m.logf("deleted the job VM %s an earlier agent left: %s", name, why)
		}
	}
	for id, runner := range records {
		if _, said := lost[id]; !said && runner.Lost == "" && (taken == nil || runner.Repository != taken.repository) {
			lost[id] = "Its job VM was gone when the agent started again."
		}
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	m.vm = taken
	for id, runner := range records {
		if m.runners == nil {
			m.runners = map[string]record{}
		}
		m.runners[id] = runner
		if why, is := lost[id]; is {
			runner.Lost = why
			if err := m.keep(id, runner); err != nil {
				m.logf("%v", err)
			}
		}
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
		if kept.in(vm) {
			ids = append(ids, id)
		}
	}
	slices.Sort(ids)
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
