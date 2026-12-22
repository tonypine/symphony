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
// in the lowest slot no runner of the VM holds. The configuration goes to the VM on `tart exec`'s standard input, into a
// file of the desktop user's alone that the job reads and deletes: on no command line, in no log.
func (m *Machine) Start(ctx context.Context, start githubrunner.Start) error {
	if !repositoryForm.MatchString(start.Repository) {
		return fmt.Errorf("%q is no repository's key", start.Repository)
	}
	m.recover(ctx)
	m.mu.Lock()
	_, held := m.runners[start.ID]
	var err error
	if held {
		err = fmt.Errorf("GitHub runner %s is on this Mac already", start.ID)
	} else {
		// From now on the VM is not deleted under the start (deleteIfIdle).
		err = m.keep(start.ID, record{Repository: start.Repository})
	}
	m.mu.Unlock()
	if err != nil {
		return err
	}
	vm, err := m.ensureVM(ctx, start.Repository)
	if err != nil {
		return err
	}
	slot, err := m.takeSlot(start.ID, vm)
	if err != nil {
		return err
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

// takeSlot gives runner id the lowest slot of vm no other runner of it holds.
func (m *Machine) takeSlot(id string, vm *jobVM) (int, error) {
	slots := m.settings().Slots
	m.mu.Lock()
	defer m.mu.Unlock()
	taken := map[int]bool{}
	for other, kept := range m.runners {
		if other != id && kept.Repository == vm.repository {
			taken[kept.Slot] = true
		}
	}
	for slot := 1; slot <= slots; slot++ {
		if !taken[slot] {
			return slot, m.keep(id, record{Repository: vm.repository, Slot: slot})
		}
	}
	return 0, fmt.Errorf("%s's job VM has no free slot: it runs %d jobs at once.", vm.repository, slots)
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

// inVM is a runner as its VM holds it: its slot, whether its launchd job runs, and how it ended once it did.
type inVM struct {
	slot      int
	running   bool
	hasStatus bool
	status    int
	// printed is what its program printed, and printedErr why it could not be read.
	printed    string
	printedErr error
}

// listScript says, as root, each runner in user uid $1's symphony-jobs folder $2: its id, its slot, whether its launchd
// job runs and its status ("-" while it has none).
const listScript = `uid=$1
cd "$2/runners" 2> /dev/null || exit 0
for id in *; do
  [ -d "$id" ] || continue
  slot=$(cat "$id/slot" 2> /dev/null || echo 0)
  status=-
  [ -f "$id/status" ] && status=$(tr -d ' \n' < "$id/status")
  running=no
  if /bin/launchctl print "gui/$uid/` + jobLabel + `$id" 2> /dev/null | grep -q 'state = running'; then running=yes; fi
  printf 'runner %s %s %s %s ' "$id" "${slot:-0}" "$running" "${status:--}"
  if [ -s "$id/log" ]; then /usr/bin/base64 -i "$id/log" | tr -d '\n'; else printf -; fi
  echo
done`

// readRunners are the runners vm holds, by id, with what each printed: one exec, shared by every caller within ListFor
// (a report, the wait for a runner's end and a command may ask at once).
func (m *Machine) readRunners(ctx context.Context, vm *jobVM) (map[string]inVM, error) {
	m.listing.Lock()
	defer m.listing.Unlock()
	if m.listed.vm == vm && time.Since(m.listed.at) < m.ListFor {
		return m.listed.runners, nil
	}
	said, err := m.asRoot(ctx, vm.name, nil, listScript, "list", vm.uid, vm.jobs())
	if err != nil {
		return nil, err
	}
	found := map[string]inVM{}
	for _, line := range strings.Split(said, "\n") {
		fields := strings.Fields(line)
		if len(fields) != 6 || fields[0] != "runner" {
			continue
		}
		runner := inVM{running: fields[3] == "yes"}
		runner.slot, _ = strconv.Atoi(fields[2])
		if fields[4] != "-" {
			status, err := strconv.Atoi(fields[4])
			runner.hasStatus, runner.status = err == nil, status
		}
		if fields[5] != "-" {
			printed, err := base64.StdEncoding.DecodeString(fields[5])
			runner.printed, runner.printedErr = string(printed), err
		}
		found[fields[1]] = runner
	}
	m.listed.vm, m.listed.at, m.listed.runners = vm, time.Now(), found
	return found, nil
}

// forgetListed has the next List read the VM again: a runner started or removed since.
func (m *Machine) forgetListed() {
	m.listing.Lock()
	defer m.listing.Unlock()
	m.listed.vm = nil
}

// List is githubrunner.Machine: every runner the Mac holds, until it is removed, as its job VM says it stands.
func (m *Machine) List(ctx context.Context) ([]githubrunner.Found, error) {
	m.recover(ctx)
	m.mu.Lock()
	vm, records, lost := m.vm, maps.Clone(m.runners), maps.Clone(m.lost)
	m.mu.Unlock()
	var inside map[string]inVM
	if vm != nil && holdsRunnerOf(records, vm.repository) {
		var err error
		if inside, err = m.readRunners(ctx, vm); err != nil {
			why, gone := m.lostVM(ctx, vm, err)
			if !gone {
				return nil, fmt.Errorf("the runners in the job VM %s could not be read: %w", vm.name, err)
			}
			for id, kept := range records {
				if kept.Repository == vm.repository {
					lost[id] = why
				}
			}
			vm = nil
		}
	}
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
			runner.TookJob = printed.TookJob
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
	return found, nil
}

func holdsRunnerOf(records map[string]record, repository string) bool {
	for _, kept := range records {
		if kept.Repository == repository {
			return true
		}
	}
	return false
}

// lostVM is, when vm no longer runs (failure is how reading it failed), why its runners ended, with the VM deleted and
// its runners kept as lost; gone is false while it runs, as failure was then something else.
func (m *Machine) lostVM(ctx context.Context, vm *jobVM, failure error) (why string, gone bool) {
	vms, err := m.localVMs(ctx)
	if err != nil || vms[vm.name] == "running" {
		return "", false
	}
	m.lifecycle.Lock()
	defer m.lifecycle.Unlock()
	why = "Its job VM stopped while it ran: " + failure.Error() + m.runSaid(vm.name)
	m.mu.Lock()
	if m.vm == vm {
		m.vm = nil
		for id, kept := range m.runners {
			if kept.Repository == vm.repository {
				if m.lost == nil {
					m.lost = map[string]string{}
				}
				m.lost[id] = why
			}
		}
	}
	m.mu.Unlock()
	if err := m.destroy(context.WithoutCancel(ctx), vm.name); err != nil {
		m.logf("the job VM %s stopped by itself, and could not be deleted: %v", vm.name, err)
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
// mark and those of its process group (which no other runner's job has: a group's number is used again once it is
// empty), and removes its folder and its slot $4's copy of the program, in the symphony-jobs folder $2.
const removeScript = sweepFunction + `uid=$1 jobs=$2 id=$3 slot=$4
/bin/launchctl bootout "gui/$uid/` + jobLabel + `$id" 2> /dev/null
set -e
group=$(cat "$jobs/runners/$id/group" 2> /dev/null || true)
for other in "$jobs"/runners/*/group; do
  if [ -f "$other" ] && [ "$other" != "$jobs/runners/$id/group" ] && [ "$(cat "$other")" = "$group" ]; then group=; fi
done
sweep "` + DesktopUser + `" "` + jobMark + `=$id" "$group"
rm -rf "$jobs/runners/$id"
if [ "$slot" -gt 0 ]; then
  chmod -R u+rwX "$jobs/slot-$slot" 2> /dev/null || true
  rm -rf "$jobs/slot-$slot/runner" "$jobs/slot-$slot/.tmp"
fi`

// Remove is githubrunner.Machine: it ends runner id's job and removes its folders in the VM, and its record; the
// repository's job VM goes with its last runner.
func (m *Machine) Remove(ctx context.Context, id string) error {
	m.recover(ctx)
	m.mu.Lock()
	kept, held := m.runners[id]
	_, lost := m.lost[id]
	vm := m.vm
	m.mu.Unlock()
	if !held {
		return nil
	}
	if !lost && vm != nil && vm.repository == kept.Repository && vm.uid != "" {
		if _, err := m.asRoot(ctx, vm.name, nil, removeScript, "remove", vm.uid, vm.jobs(), id, strconv.Itoa(kept.Slot)); err != nil {
			if _, gone := m.lostVM(ctx, vm, err); !gone {
				return fmt.Errorf("GitHub runner %s could not be removed from its job VM: %w", id, err)
			}
		}
	}
	m.forgetListed()
	m.mu.Lock()
	err := m.forget(id)
	m.mu.Unlock()
	if err != nil {
		return err
	}
	return m.deleteIfIdle(ctx, kept.Repository)
}
