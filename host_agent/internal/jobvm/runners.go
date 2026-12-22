package jobvm

import (
	"archive/tar"
	"compress/gzip"
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/githubrunner"
)

// In the VM, the desktop user's symphony-jobs folder (jobVM.jobs) holds GitHub's runner program (program/, put there once
// for each VM from the tarball the Mac fetched and checked), a folder for each slot (slot-<n>/, where a job's copy of the
// program runs, fresh for each job) and one for each runner (runners/<id>/: its configuration until its job reads it,
// its slot, its launchd job, its job script, what it printed and, once it ended, its status).

// Start is githubrunner.Machine: it starts runner start.ID in its repository's job VM, which it makes when there is none,
// in the lowest slot no runner of the VM holds; while every slot is held and one of them is the slot of a runner that
// ended or is being removed, it waits for that removal. The configuration goes to the VM on `tart exec`'s standard input,
// into a file of the desktop user's alone that the job reads and deletes: on no command line, in no log. A start for a
// runner the Mac holds already, for the same repository, does nothing: Symphony sends a start again while it waits.
func (m *Machine) Start(ctx context.Context, start githubrunner.Start) error {
	if !repositoryForm.MatchString(start.Repository) {
		return fmt.Errorf("%q is no repository's key", start.Repository)
	}
	if !idForm.MatchString(start.ID) {
		return fmt.Errorf("%q is no runner's id", start.ID)
	}
	m.recover(ctx)
	m.mu.Lock()
	kept, held := m.runners[start.ID]
	var err error
	switch {
	case held && kept.Repository == start.Repository:
		m.mu.Unlock()
		return nil
	case held:
		err = fmt.Errorf("GitHub runner %s is on this Mac already, for %s", start.ID, kept.Repository)
	default:
		// From now on the VM is not deleted under the start (goes).
		err = m.keep(start.ID, record{Repository: start.Repository})
	}
	m.mu.Unlock()
	if err != nil {
		return err
	}
	var vm *jobVM
	slot := 0
	for slot == 0 {
		if vm, err = m.ensureVM(ctx, start.Repository); err != nil {
			return err
		}
		if slot, err = m.takeSlot(ctx, start.ID, vm); err != nil {
			return err
		}
	}
	runner := vm.jobs() + "/runners/" + start.ID
	job := launchdJob(jobLabel+start.ID, []string{JobStarter, "/bin/sh", runner + "/job.sh"}, jobEnvironment(start.ID, slot), runner+"/log", "Aqua")
	if _, err := m.asRoot(ctx, vm.name, strings.NewReader(start.Configuration), launchScript, "launch",
		DesktopUser, vm.uid, vm.jobs(), start.ID, strconv.Itoa(slot), job, jobScript); err != nil {
		return fmt.Errorf("The runner could not be started in the job VM: %w", err)
	}
	m.forgetListed()
	return nil
}

// jobMark is the variable a runner's job and all it starts carry, its id the value: its end finds them by it (sweep), in
// whatever process group they put themselves. The slot's own (SYMPHONY_RUNNER_SLOT) finds, before a job, what one before
// it in the slot left.
const jobMark = "SYMPHONY_JOB"

// jobEnvironment is what runner id's job runs with in slot: the desktop user's, its marks, and its slot's places on the
// cache disk.
func jobEnvironment(id string, slot int) map[string]string {
	return map[string]string{
		jobMark: id, "HOME": "/Users/" + DesktopUser, "USER": DesktopUser, "LOGNAME": DesktopUser, "SHELL": "/bin/zsh", "LANG": "en_US.UTF-8",
		"PATH":                 "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
		"SYMPHONY_RUNNER_SLOT": strconv.Itoa(slot),
		"SYMPHONY_CI_CACHE":    CacheVolume + "/ci-cache",
		"SYMPHONY_CI_WORK":     CacheVolume + "/work-slot-" + strconv.Itoa(slot),
		"RUNNER_TOOL_CACHE":    CacheVolume + "/tools", "AGENT_TOOLSDIRECTORY": CacheVolume + "/tools",
	}
}

// sweepFunction ends user $1's processes whose environment holds $2 ("NAME=value"), and those of process group $3 when it
// is not "": TERM, then KILL for those still there two seconds on; it says those still there after it. The group finds
// what macOS shows no environment of (its own programs: /bin/sleep's is hidden), and the mark what left the group. The
// sweeping shell, its parent and its children are left out, as their command lines may hold the mark; awk is given it
// as MARK=, which no process carries.
const sweepFunction = `sweep() {
  for round in 1 2 3 4 5 6 7 8 9 10 11 12; do
    pids=$(/bin/ps -E -ww -U "$1" -o pid=,ppid=,pgid=,command= | MARK="$2" GROUP="${3:-}" /usr/bin/awk -v self=$$ -v parent=$PPID '
      { line = $0 " " }
      $1 != self && $1 != parent && $2 != self && (index(line, " " ENVIRON["MARK"] " ") || (ENVIRON["GROUP"] != "" && $3 == ENVIRON["GROUP"])) { print $1 }')
    [ -z "$pids" ] && return 0
    if [ "$round" -le 4 ]; then kill -TERM $pids 2> /dev/null; else kill -KILL $pids 2> /dev/null; fi
    sleep 0.5
  done
  echo "processes that carry $2 still run: $pids"
  return 1
}
`

// launchScript is run as root in the VM: it ends what an earlier job left in slot $5, writes runner $4's folder, its
// configuration from standard input (the user's alone), its slot, its launchd job $6 and its job script $7, and loads
// the job in the desktop session of user $1 (uid $2), whose symphony-jobs folder is $3.
const launchScript = sweepFunction + `set -eu
user=$1 uid=$2 jobs=$3 id=$4 slot=$5
runner="$jobs/runners/$id"
sweep "$user" "SYMPHONY_RUNNER_SLOT=$slot"
umask 077
mkdir -p "$jobs/runners" "$jobs/slot-$slot"
rm -rf "$runner"
mkdir "$runner"
cat > "$runner/configuration"
printf '%s\n' "$slot" > "$runner/slot"
printf '%s' "$7" > "$runner/job.sh"
printf '%s' "$6" > "$runner/job.plist"
chmod 644 "$runner/job.plist"
chown "$user" "$jobs/runners" "$jobs/slot-$slot" "$runner" "$runner/configuration" "$runner/slot" "$runner/job.sh"
/bin/launchctl bootstrap "gui/$uid" "$runner/job.plist"`

// jobScript is a runner's job, run by JobStarter as the desktop user: it keeps its process group, which its removal ends
// (removeScript), reads its configuration and deletes it, gives
// its slot a fresh copy of GitHub's program, and runs it with the configuration in ACTIONS_RUNNER_INPUT_JITCONFIG, which
// GitHub's program reads and its jobs' steps do not inherit. It keeps how the program ended in status, as a person
// reads it; one it could not start ends with 125 and says why.
const jobScript = `runner=$(dirname "$0")
/bin/ps -o pgid= -p $$ | tr -d ' ' > "$runner/group"
place=$(dirname "$(dirname "$runner")")/slot-$SYMPHONY_RUNNER_SLOT
finish() { echo "$1" > "$runner/status.new" && mv "$runner/status.new" "$runner/status"; exit 0; }
umask 077
configuration=$(cat "$runner/configuration") || { echo "The runner's configuration could not be read."; finish 125; }
rm -f "$runner/configuration"
cd "$place" && { chmod -R u+rwX runner .tmp 2> /dev/null; rm -rf runner .tmp; } && mkdir -p runner .tmp "$SYMPHONY_CI_WORK" &&
  cp -cR ../program/. runner && cd runner || { echo "Slot $SYMPHONY_RUNNER_SLOT could not be readied for the job."; finish 125; }
export TMPDIR="$place/.tmp/"
export ACTIONS_RUNNER_INPUT_JITCONFIG="$configuration"
unset configuration
./run.sh
finish $?
`

// takeSlot gives runner id the lowest slot of vm no other runner of it holds; 0 when vm is no longer the job VM, or is
// spent, for the start to look again. While none is free, it waits for a runner's removal that goes on, or that comes
// for a runner that ended (Symphony takes its end, then removes it); with neither, the start asks for more than the VM
// runs.
func (m *Machine) takeSlot(ctx context.Context, id string, vm *jobVM) (int, error) {
	slots := m.settings().Slots
	for {
		m.mu.Lock()
		if m.vm != vm || vm.spent {
			m.mu.Unlock()
			return 0, nil
		}
		taken := map[int]bool{}
		var holders []string
		removing := false
		for other, kept := range m.runners {
			if other != id && kept.Repository == vm.repository && kept.Slot > 0 {
				taken[kept.Slot] = true
				holders = append(holders, other)
				removing = removing || m.removing[other]
			}
		}
		for slot := 1; slot <= slots; slot++ {
			if !taken[slot] {
				err := m.keep(id, record{Repository: vm.repository, Slot: slot})
				m.mu.Unlock()
				m.forgetListed()
				return slot, err
			}
		}
		changed := m.changes()
		m.mu.Unlock()
		if !removing {
			inside, err := m.readRunners(ctx, vm)
			if err != nil {
				return 0, fmt.Errorf("%s's job VM has no free slot, and its runners could not be read: %w", vm.repository, err)
			}
			for _, holder := range holders {
				removing = removing || !inside[holder].running
			}
		}
		if !removing {
			return 0, fmt.Errorf("%s's job VM has no free slot: it runs %d jobs at once.", vm.repository, slots)
		}
		if err := m.waitFor(ctx, "a slot of "+vm.repository+"'s job VM, once its ended runner is removed", changed); err != nil {
			return 0, err
		}
	}
}

// writeTarball writes folder to out as a gzipped tarball: its files, folders and links, with their modes.
func writeTarball(out io.Writer, folder string) error {
	zipped := gzip.NewWriter(out)
	archive := tar.NewWriter(zipped)
	err := filepath.WalkDir(folder, func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		name, err := filepath.Rel(folder, path)
		if err != nil || name == "." {
			return err
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		link := ""
		if info.Mode()&fs.ModeSymlink != 0 {
			if link, err = os.Readlink(path); err != nil {
				return err
			}
		}
		header, err := tar.FileInfoHeader(info, link)
		if err != nil {
			return err
		}
		header.Name = filepath.ToSlash(name)
		header.Uname, header.Gname, header.Uid, header.Gid = "", "", 0, 0
		if err := archive.WriteHeader(header); err != nil {
			return err
		}
		if !info.Mode().IsRegular() {
			return nil
		}
		file, err := os.Open(path)
		if err != nil {
			return err
		}
		defer file.Close()
		_, err = io.Copy(archive, file)
		return err
	})
	if err != nil {
		return err
	}
	if err := archive.Close(); err != nil {
		return err
	}
	return zipped.Close()
}

// inVM is a runner as its VM holds it: whether its launchd job runs, how it ended once it did, whether it took a job, and
// the end of what it printed.
type inVM struct {
	running   bool
	hasStatus bool
	status    int
	tookJob   bool
	// printed is the end of what its program printed (printedBytes at most), and printedErr why it could not be read.
	printed    string
	printedErr error
}

// printedBytes is the most of a runner's log a listing carries: the end of it. Whether it took a job is looked for in the
// whole log, in the VM.
const printedBytes = 64 << 10

// listScript says, as root, each runner $3 on (those the Mac started) in user uid $1's symphony-jobs folder $2: its id,
// whether its launchd job runs, its status ("-" while it has none), whether its log says it took a job, and the end of
// its log (printedBytes at most), in base64 ("-" for none). A folder the Mac did not name is not read.
const listScript = `uid=$1 jobs=$2
shift 2
for id in "$@"; do
  runner="$jobs/runners/$id"
  [ -d "$runner" ] || continue
  status=-
  [ -f "$runner/status" ] && status=$(head -c 16 "$runner/status" | tr -cd '0-9')
  running=no
  if /bin/launchctl print "gui/$uid/` + jobLabel + `$id" 2> /dev/null | grep -q 'state = running'; then running=yes; fi
  took=no
  /usr/bin/grep -Eq '^([^ ]+ [^ ]+Z: )?Running job: ' "$runner/log" 2> /dev/null && took=yes
  printf 'runner %s %s %s %s ' "$id" "$running" "${status:--}" "$took"
  if [ -s "$runner/log" ]; then /usr/bin/tail -c ` + "65536" + ` "$runner/log" | /usr/bin/base64 | tr -d '\n'; else printf -; fi
  echo
done`

// readRunners are the runners the Mac started in vm, by id, with what each printed: one exec, shared by every caller
// within ListFor (a report, the wait for a runner's end and a command may ask at once). What the VM says is checked as
// what it must be: a runner it was asked of, a status of 0 to 255; anything else is left out.
func (m *Machine) readRunners(ctx context.Context, vm *jobVM) (map[string]inVM, error) {
	return m.readRunnersIn(ctx, vm, vm.jobs())
}

// readRunnersIn is readRunners with the VM's symphony-jobs folder at jobs.
func (m *Machine) readRunnersIn(ctx context.Context, vm *jobVM, jobs string) (map[string]inVM, error) {
	m.listing.Lock()
	defer m.listing.Unlock()
	if m.listed.vm == vm && time.Since(m.listed.at) < m.ListFor {
		return m.listed.runners, nil
	}
	m.mu.Lock()
	asked := map[string]bool{}
	ids := []string{}
	for id, kept := range m.runners {
		if kept.Repository == vm.repository && kept.Slot > 0 {
			asked[id] = true
			ids = append(ids, id)
		}
	}
	m.mu.Unlock()
	said, err := m.asRoot(ctx, vm.name, nil, listScript, "list", append([]string{vm.uid, jobs}, ids...)...)
	if err != nil {
		return nil, err
	}
	m.heard(vm)
	found := map[string]inVM{}
	for _, line := range strings.Split(said, "\n") {
		fields := strings.Fields(line)
		if len(fields) != 6 || fields[0] != "runner" || !asked[fields[1]] || fields[2] != "yes" && fields[2] != "no" {
			continue
		}
		runner := inVM{running: fields[2] == "yes", tookJob: fields[4] == "yes"}
		if status, err := strconv.Atoi(fields[3]); err == nil && status >= 0 && status <= 255 && len(fields[3]) <= 3 {
			runner.hasStatus, runner.status = true, status
		}
		if fields[5] != "-" {
			printed, err := base64.StdEncoding.DecodeString(fields[5])
			if err == nil && len(printed) > printedBytes {
				err = fmt.Errorf("the VM sent %d bytes of it, more than the %d asked for", len(printed), printedBytes)
				printed = printed[len(printed)-printedBytes:]
			}
			runner.printed, runner.printedErr = string(printed), err
		}
		found[fields[1]] = runner
	}
	m.listed.vm, m.listed.at, m.listed.runners = vm, time.Now(), found
	return found, nil
}

// heard notes that vm's guest answered: it is no longer silent.
func (m *Machine) heard(vm *jobVM) {
	m.mu.Lock()
	vm.silentSince = time.Time{}
	m.mu.Unlock()
}

// forgetListed has the next List read the VM again: a runner started or removed since.
func (m *Machine) forgetListed() {
	m.listing.Lock()
	defer m.listing.Unlock()
	m.listed.vm = nil
}

// List is githubrunner.Machine: every runner the Mac holds, until it is removed, as its job VM says it stands. A job VM
// that stopped, or whose guest has not answered for GuestWait, is lost (lostVM): its runners are listed as ended, with
// why, and it is deleted.
func (m *Machine) List(ctx context.Context) ([]githubrunner.Found, error) {
	m.recover(ctx)
	m.settle(ctx)
	for look := 0; ; look++ {
		m.mu.Lock()
		vm, records, lost := m.vm, maps.Clone(m.runners), maps.Clone(m.lost)
		m.mu.Unlock()
		var inside map[string]inVM
		if vm != nil && holdsRunnerIn(records, vm.repository) {
			var err error
			if inside, err = m.readRunners(ctx, vm); err != nil {
				if _, gone := m.lostVM(ctx, vm, err); !gone || look > 0 {
					return nil, fmt.Errorf("the runners in the job VM %s could not be read: %w", vm.name, err)
				}
				// Once more, as the VM's loss left them.
				continue
			}
		}
		return standing(vm, records, lost, inside), nil
	}
}

// standing is how each runner of records stands: lost with why, cut short when vm, the job VM, is not its own or holds no
// such runner, else as inside, the VM's listing, says.
func standing(vm *jobVM, records map[string]record, lost map[string]string, inside map[string]inVM) []githubrunner.Found {
	found := []githubrunner.Found{}
	for id, kept := range records {
		runner := githubrunner.Found{ID: id, Status: 137}
		state, there := inside[id]
		switch {
		case lost[id] != "":
			runner.Why = lost[id]
		case vm == nil || vm.repository != kept.Repository || !there:
			runner.Why = "Its start was cut short before its job ran."
		default:
			runner.Running = state.running
			printed, err := githubrunner.ReadPrinted(strings.NewReader(state.printed), state.running)
			err = errors.Join(state.printedErr, err)
			runner.TookJob = state.tookJob || printed.TookJob
			if !runner.Running {
				runner.Output = printed.Last()
				if err != nil {
					runner.Output += "What it printed could not be read: " + err.Error()
				}
				switch {
				case !state.hasStatus:
					runner.Why = "It ended without saying how: its job was ended from outside."
				case state.status != 0:
					runner.Status, runner.Why = state.status, fmt.Sprintf("Its program ended with status %d.", state.status)
				default:
					runner.Status = 0
				}
			}
			if runner.Running {
				runner.Status = 0
			}
		}
		found = append(found, runner)
	}
	return found
}

// holdsRunnerIn is whether records hold a runner that has a slot in repository's job VM.
func holdsRunnerIn(records map[string]record, repository string) bool {
	for _, kept := range records {
		if kept.Repository == repository && kept.Slot > 0 {
			return true
		}
	}
	return false
}

// lostVM is, when failure is how a command in vm failed, whether vm is lost: it stopped, or its guest has not answered
// for GuestWait, counted from the first failure since it last answered. A lost VM is deleted and its runners are kept as
// ended, with why; gone is false while it is not lost. Once the job VM is another VM than vm, vm went already, and
// nothing is done.
func (m *Machine) lostVM(ctx context.Context, vm *jobVM, failure error) (why string, gone bool) {
	now := m.now()
	m.mu.Lock()
	if vm.silentSince.IsZero() {
		vm.silentSince = now
	}
	silentFor := now.Sub(vm.silentSince)
	m.mu.Unlock()
	vms, err := m.localVMs(ctx)
	stopped := err == nil && vms[vm.name] != "running"
	if !stopped && silentFor < m.GuestWait {
		return "", false
	}
	m.lifecycle.Lock()
	defer m.lifecycle.Unlock()
	if stopped {
		why = "Its job VM stopped while it ran: " + failure.Error() + m.runSaid(vm.name)
	} else {
		why = fmt.Sprintf("Its job VM stopped answering for %s: %s", silentFor.Round(time.Second), failure.Error())
	}
	m.mu.Lock()
	if m.vm != vm {
		m.mu.Unlock()
		return why, true
	}
	m.vm = nil
	for id, kept := range m.runners {
		if kept.Repository == vm.repository {
			if m.lost == nil {
				m.lost = map[string]string{}
			}
			m.lost[id] = why
		}
	}
	m.notify()
	m.mu.Unlock()
	m.forgetListed()
	if err := m.destroy(context.WithoutCancel(ctx), vm.name); err != nil {
		m.logf("the job VM %s is lost (%s), and could not be deleted: %v", vm.name, why, err)
	} else {
		m.logf("deleted the job VM %s: %s", vm.name, why)
	}
	return why, true
}

// AwaitEnd is githubrunner.Machine: it looks every Poll until runner id no longer runs.
func (m *Machine) AwaitEnd(ctx context.Context, id string) error {
	for {
		found, err := m.List(ctx)
		if err != nil {
			return err
		}
		running := false
		for _, runner := range found {
			running = running || runner.ID == id && runner.Running
		}
		if !running {
			return nil
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		default:
		}
		m.Sleep(m.Poll)
	}
}

// removeScript ends, as root, runner $3's launchd job in user uid $1's desktop session, every process that carries its
// mark and those of its process group, and removes its folder and its slot $4's copy of the program, in the
// symphony-jobs folder $2. The group is the job's own word (its group file): it is used only as a number above 1 that no
// other runner's group file says too (a group's number is used again once it is empty). A process still there after the
// sweep ends it with status 3, its folders left.
const removeScript = sweepFunction + `uid=$1 jobs=$2 id=$3 slot=$4
/bin/launchctl bootout "gui/$uid/` + jobLabel + `$id" 2> /dev/null
set -e
group=$(head -c 16 "$jobs/runners/$id/group" 2> /dev/null | tr -d ' \n' || true)
case "$group" in '' | *[!0-9]* | 0 | 1) group= ;; esac
for other in "$jobs"/runners/*/group; do
  if [ -f "$other" ] && [ "$other" != "$jobs/runners/$id/group" ] && [ "$(head -c 16 "$other" | tr -d ' \n')" = "$group" ]; then group=; fi
done
sweep "` + DesktopUser + `" "` + jobMark + `=$id" "$group" || exit 3
rm -rf "$jobs/runners/$id"
if [ "$slot" -gt 0 ]; then
  chmod -R u+rwX "$jobs/slot-$slot" 2> /dev/null || true
  rm -rf "$jobs/slot-$slot/runner" "$jobs/slot-$slot/.tmp"
fi`

// Remove is githubrunner.Machine: it ends runner id's job and removes its folders in the VM, and its record. A removal that
// leaves a process of the job spends the VM: the runner is forgotten all the same, no runner starts in the VM any more,
// and it goes once none of its runners is left. A VM that stopped, or stopped answering, is lost (lostVM). Whether the VM
// goes then is Symphony's to say (Keep, settle).
func (m *Machine) Remove(ctx context.Context, id string) error {
	m.recover(ctx)
	m.mu.Lock()
	kept, held := m.runners[id]
	_, lost := m.lost[id]
	vm := m.vm
	if held {
		if m.removing == nil {
			m.removing = map[string]bool{}
		}
		m.removing[id] = true
	}
	m.mu.Unlock()
	if !held {
		return nil
	}
	defer func() {
		m.mu.Lock()
		delete(m.removing, id)
		m.notify()
		m.mu.Unlock()
	}()
	if !lost && vm != nil && vm.repository == kept.Repository && kept.Slot > 0 && vm.uid != "" {
		_, err := m.asRoot(ctx, vm.name, nil, removeScript, "remove", vm.uid, vm.jobs(), id, strconv.Itoa(kept.Slot))
		switch {
		case err == nil:
			m.heard(vm)
		case strings.Contains(err.Error(), "exit status 3"):
			m.heard(vm)
			m.mu.Lock()
			vm.spent = true
			m.mu.Unlock()
			m.logf("GitHub runner %s left a process in the job VM %s, which goes once none of its runners is left: %v", id, vm.name, err)
		default:
			if _, gone := m.lostVM(ctx, vm, err); !gone {
				return fmt.Errorf("GitHub runner %s could not be removed from its job VM: %w", id, err)
			}
		}
	}
	m.forgetListed()
	m.mu.Lock()
	err := m.forget(id)
	m.mu.Unlock()
	m.settle(ctx)
	return err
}
