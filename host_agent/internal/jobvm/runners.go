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
	"slices"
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
// The launch in the VM has LaunchWithin to end: a guest that does not end it is one that does not answer, and its VM
// takes no other runner from then on. A runner whose VM was found, while it was launched, to have run code that is not
// its repository's (Distrust) is stopped before it takes a job, and its start fails saying so.
func (m *Machine) Start(ctx context.Context, start githubrunner.Start) error {
	if !repositoryForm.MatchString(start.Repository) {
		return fmt.Errorf("%q is no repository's key", start.Repository)
	}
	if !idForm.MatchString(start.ID) {
		return fmt.Errorf("%q is no runner's id", start.ID)
	}
	if err := m.recover(ctx); err != nil {
		return err
	}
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
	// From its slot until its launch ended, the runner is starting, whatever its VM says of it (takeSlot).
	defer func() {
		m.mu.Lock()
		delete(m.launching, start.ID)
		m.mu.Unlock()
	}()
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
	job := LaunchdJob(jobLabel+start.ID, []string{JobStarter, "/bin/sh", runner + "/job.sh"}, jobEnvironment(start.ID, slot), runner+"/log", "Aqua")
	within := m.LaunchWithin
	if within == 0 {
		within = defaultLaunchWithin
	}
	launching, cancel := context.WithTimeout(ctx, within)
	defer cancel()
	_, err = m.asRoot(launching, vm.name, strings.NewReader(start.Configuration), launchScript, "launch",
		DesktopUser, vm.uid, vm.jobs(), start.ID, strconv.Itoa(slot), job, jobScript)
	m.forgetListed()
	switch {
	case err == nil:
		// In one look: Distrust leaves a runner that is launching to its start, and stops one that no longer is.
		m.mu.Lock()
		delete(m.launching, start.ID)
		distrusted := vm.untrusted
		m.mu.Unlock()
		if !distrusted {
			return nil
		}
		if err := m.Remove(context.WithoutCancel(ctx), start.ID); err != nil {
			m.logf("%v", err)
		}
		return fmt.Errorf("%s's job VM ran a job whose code is not its repository's while the runner started, so the runner was stopped before it took a job; the job VM is deleted once those in it ended.", vm.repository)
	case ctx.Err() == nil && errors.Is(launching.Err(), context.DeadlineExceeded):
		// A guest that does not end a launch is a guest that does not answer (lostVM); while it is not lost by that, no
		// other runner starts in it and it goes once those in it ended.
		why := fmt.Sprintf("its guest did not end the launch of GitHub runner %s within %s", start.ID, within)
		if _, gone := m.lostVM(ctx, vm, err); !gone {
			if _, failure := m.spend(vm, why, false); failure != nil {
				m.logf("%v", failure)
			}
		}
		return fmt.Errorf("The runner's launch in the job VM did not end within %s, so the job VM takes no other runner and is deleted once those in it ended: %w", within, err)
	}
	return fmt.Errorf("The runner could not be started in the job VM: %w", err)
}

// jobMark is the variable a runner's job and all it starts carry, its id the value: its end finds them by it (sweep), in
// whatever process group they put themselves. The slot's own (SYMPHONY_RUNNER_SLOT) finds, before a job, what one before
// it in the slot left.
const jobMark = "SYMPHONY_JOB"

// jobEnvironment is what runner id's job runs with in slot: the desktop user's, its marks, and its slot's places on the
// cache disk. The tools a job installs, GitHub's set-up actions' and mise's, are a slot's own: two jobs that install one at
// the same time in one folder find each other's half unpacked, which jobs on GitHub's runners never do.
func jobEnvironment(id string, slot int) map[string]string {
	ofSlot := func(folder string) string { return CacheVolume + "/" + folder + "-slot-" + strconv.Itoa(slot) }
	return map[string]string{
		jobMark: id, "HOME": "/Users/" + DesktopUser, "USER": DesktopUser, "LOGNAME": DesktopUser, "SHELL": "/bin/zsh", "LANG": "en_US.UTF-8",
		"PATH":                 "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
		"SYMPHONY_RUNNER_SLOT": strconv.Itoa(slot),
		"SYMPHONY_CI_CACHE":    CacheVolume + "/ci-cache",
		"SYMPHONY_CI_WORK":     ofSlot("work"),
		"RUNNER_TOOL_CACHE":    ofSlot("tools"), "AGENT_TOOLSDIRECTORY": ofSlot("tools"),
		"MISE_DATA_DIR": ofSlot("mise"),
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

// startedFunction waits until launchd has started job $2 once, asked through $1 (launchctl). A desktop user's launchd
// holds every job back for some seconds after the login ("on-demand-only mode"), and one it holds reads as one that is
// not running, as one that ended does; only how often it ran tells them apart. A job not started within a minute, or one
// launchd no longer has, is an error, and says so.
const startedFunction = `started() {
  for round in $(/usr/bin/seq 300); do
    job=$("$1" print "$2") || { echo "launchd no longer has the runner's job."; return 1; }
    printf '%s\n' "$job" | /usr/bin/grep -Eq '^[[:space:]]*runs = 0$' || return 0
    sleep 0.2
  done
  echo "launchd did not start the runner's job within a minute."
  return 1
}
`

// questionsFunction takes down what macOS asks over the desktop of user $3 (a program's first look on the local network, a
// permission), which nobody is there to answer and which would cover the next job's windows, by ending the program that
// shows it ($2 is pkill): macOS takes it for no answer. With another runner's job there ($1 is launchctl) it is left, for
// that job may be the one to answer it.
const questionsFunction = `questions() {
  if ! "$1" print "gui/$3" | /usr/bin/awk '$1 > 0 && index($3, "` + jobLabel + `") == 1 { found = 1 } END { exit !found }'; then
    "$2" -x -U "$3" UserNotificationCenter || true
  fi
}
`

// launchScript is run as root in the VM: it ends what an earlier job left in slot $5 and on the screen, writes runner $4's folder, its
// configuration from standard input (the user's alone), its slot, its launchd job $6 and its job script $7, and loads
// the job in the desktop session of user $1 (uid $2), whose symphony-jobs folder is $3. It ends once launchd has started
// the job (startedFunction), so a runner whose launch ended and that does not run has ended; a job launchd does not start is taken back.
const launchScript = sweepFunction + questionsFunction + startedFunction + `set -eu
user=$1 uid=$2 jobs=$3 id=$4 slot=$5
runner="$jobs/runners/$id"
sweep "$user" "SYMPHONY_RUNNER_SLOT=$slot"
questions /bin/launchctl /usr/bin/pkill "$uid"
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
/bin/launchctl bootstrap "gui/$uid" "$runner/job.plist"
started /bin/launchctl "gui/$uid/` + jobLabel + `$id" || { /bin/launchctl bootout "gui/$uid/` + jobLabel + `$id" 2> /dev/null; exit 1; }`

// jobScript is a runner's job, run by JobStarter as the desktop user: it keeps its process group, which its removal ends
// (removeScript), reads its configuration and deletes it, gives
// its slot a fresh copy of GitHub's program, and runs it with the configuration in ACTIONS_RUNNER_INPUT_JITCONFIG, which
// GitHub's program reads and its jobs' steps do not inherit. What it writes itself is the user's alone; the job's own files get
// the mode they get on GitHub's runners (umask 022), so what a job makes for another user is there for it. It keeps how the program ended in status, as a person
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
(umask 022; exec ./run.sh)
finish $?
`

// takeSlot gives runner id the lowest slot of vm no other runner of it holds; 0 when vm is no longer the job VM, or takes
// no new runner, for the start to look again. While none is free, it waits for a runner's removal that goes on, or that
// comes for a runner that ended (Symphony takes its end, then removes it); with neither, the start asks for more than
// the VM runs. The Mac's record of the VM names the runner before the runner's own record has the slot.
func (m *Machine) takeSlot(ctx context.Context, id string, vm *jobVM) (int, error) {
	for {
		slots := m.settings().Slots
		m.mu.Lock()
		if m.vm != vm || vm.unusable() != "" {
			m.mu.Unlock()
			return 0, nil
		}
		taken := map[int]bool{}
		var holders []string
		for other, kept := range m.runners {
			if other != id && kept.in(vm) {
				taken[kept.Slot] = true
				holders = append(holders, other)
			}
		}
		for slot := 1; slot <= slots; slot++ {
			if taken[slot] {
				continue
			}
			err := error(nil)
			if !slices.Contains(vm.had, id) {
				vm.had = append(slices.Clone(vm.had), id)
				err = m.writeVMRecord(vm.name, vm.record())
			}
			if err == nil {
				err = m.keep(id, record{Repository: vm.repository, Slot: slot})
			}
			if err == nil {
				if m.launching == nil {
					m.launching = map[string]bool{}
				}
				m.launching[id] = true
			}
			m.mu.Unlock()
			m.forgetListed()
			return slot, err
		}
		changed := m.changes()
		m.mu.Unlock()
		ended, err := m.awaitingRemoval(ctx, vm, holders)
		if err != nil {
			return 0, fmt.Errorf("%s's job VM has no free slot, and its runners could not be read: %w", vm.repository, err)
		}
		if ended == 0 {
			return 0, fmt.Errorf("%s's job VM has no free slot: it runs %d jobs at once.", vm.repository, slots)
		}
		if err := m.waitFor(ctx, "a slot of "+vm.repository+"'s job VM, once its ended runner is removed", changed); err != nil {
			return 0, err
		}
	}
}

// awaitingRemoval is how many of holders, runners with a slot in vm, only await their removal: one whose removal goes
// on, or one the VM showed to have ended. A runner has ended once its VM no longer says it runs and said it ran before
// or gave it a status, or once its launch is over and the VM holds nothing of it (its start was cut short). One whose
// launch has not ended, or that its VM has not shown running yet, is starting: it awaits nothing.
func (m *Machine) awaitingRemoval(ctx context.Context, vm *jobVM, holders []string) (int, error) {
	m.mu.Lock()
	removing := 0
	for _, holder := range holders {
		if m.removing[holder] {
			removing++
		}
	}
	m.mu.Unlock()
	if removing == len(holders) {
		return removing, nil
	}
	inside, err := m.readRunners(ctx, vm)
	if err != nil {
		return 0, err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	ended := 0
	for _, holder := range holders {
		state, there := inside[holder]
		switch {
		case m.removing[holder]:
			ended++
		case m.launching[holder]:
		case !there, !state.running && (state.hasStatus || m.runners[holder].Ran):
			ended++
		}
	}
	return ended, nil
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
		if kept.in(vm) {
			asked[id] = true
			ids = append(ids, id)
		}
	}
	m.mu.Unlock()
	slices.Sort(ids)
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
			runner.printed, runner.printedErr = decodePrinted(fields[5])
		}
		found[fields[1]] = runner
	}
	// A runner its VM said runs is known to have run, from now on and after an agent's start (awaitingRemoval).
	m.mu.Lock()
	for id, runner := range found {
		if kept, held := m.runners[id]; held && runner.running && !kept.Ran && kept.in(vm) {
			kept.Ran = true
			if err := m.keep(id, kept); err != nil {
				m.logf("%v", err)
			}
		}
	}
	m.mu.Unlock()
	m.listed.vm, m.listed.at, m.listed.runners = vm, time.Now(), found
	return found, nil
}

// decodePrinted is the end of a runner's log as its VM sent it, in base64: printedBytes at most are kept, whatever the VM
// sent. A field longer than printedBytes of base64 is refused before it is decoded, and so is what does not decode:
// nothing of either is kept.
func decodePrinted(field string) (string, error) {
	if most := base64.StdEncoding.EncodedLen(printedBytes); len(field) > most {
		return "", fmt.Errorf("the VM sent %d bytes of base64 for it, more than the %d that %d bytes of log take", len(field), most, printedBytes)
	}
	printed, err := base64.StdEncoding.DecodeString(field)
	if err != nil {
		return "", fmt.Errorf("the VM sent what is no base64 for it: %w", err)
	}
	return string(printed), nil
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
	if err := m.recover(ctx); err != nil {
		return nil, err
	}
	m.settle(ctx)
	for look := 0; ; look++ {
		m.mu.Lock()
		vm, records := m.vm, maps.Clone(m.runners)
		m.mu.Unlock()
		var inside map[string]inVM
		if vm != nil && holdsRunnerIn(records, vm) {
			var err error
			if inside, err = m.readRunners(ctx, vm); err != nil {
				if _, gone := m.lostVM(ctx, vm, err); !gone || look > 0 {
					return nil, fmt.Errorf("the runners in the job VM %s could not be read: %w", vm.name, err)
				}
				// Once more, as the VM's loss left them.
				continue
			}
		}
		return standing(vm, records, inside), nil
	}
}

// standing is how each runner of records stands: lost with why, cut short when vm, the job VM, is not its own or holds no
// such runner, else as inside, the VM's listing, says.
func standing(vm *jobVM, records map[string]record, inside map[string]inVM) []githubrunner.Found {
	found := []githubrunner.Found{}
	for id, kept := range records {
		runner := githubrunner.Found{ID: id, Status: 137}
		state, there := inside[id]
		switch {
		case kept.Lost != "":
			runner.Why = kept.Lost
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

// holdsRunnerIn is whether records hold a runner that has a slot in job VM vm.
func holdsRunnerIn(records map[string]record, vm *jobVM) bool {
	for _, kept := range records {
		if kept.in(vm) {
			return true
		}
	}
	return false
}

// lostVM is, when failure is how a command in vm failed, whether vm is lost: it stopped, or its guest has not answered
// for GuestWait, counted from the first failure since it last answered. A lost VM is deleted and the runners that had a
// slot in it are kept as ended, with why, their records saying so before it is deleted; a start that has no slot yet was
// never in it, and goes on into the next VM. gone is false while it is not lost. Once the job VM is another VM than vm,
// vm went already, and nothing is done.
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
	if stopped {
		why = "Its job VM stopped while it ran: " + failure.Error() + m.runSaid(vm.name)
	} else {
		why = fmt.Sprintf("Its job VM stopped answering for %s: %s", silentFor.Round(time.Second), failure.Error())
	}
	m.lose(ctx, vm, why)
	return why, true
}

// lose deletes job VM vm as lost, why saying why: the runners that had a slot in it are kept as ended, with why, their
// records saying so before it is deleted. Once the job VM is another VM than vm, vm went already, and nothing is done.
func (m *Machine) lose(ctx context.Context, vm *jobVM, why string) {
	m.lifecycle.Lock()
	defer m.lifecycle.Unlock()
	m.mu.Lock()
	if m.vm != vm {
		m.mu.Unlock()
		return
	}
	m.vm = nil
	for id, kept := range m.runners {
		if kept.in(vm) {
			kept.Lost = why
			if err := m.keep(id, kept); err != nil {
				m.logf("%v", err)
			}
		}
	}
	m.notify()
	m.mu.Unlock()
	m.forgetListed()
	if err := m.discard(context.WithoutCancel(ctx), vm.name, why); err != nil {
		m.logf("the job VM %s is lost (%s), and could not be deleted; it is tried again at the next look: %v", vm.name, why, err)
	} else {
		m.logf("deleted the job VM %s: %s", vm.name, why)
	}
}

// unjudgedFor is, for a removal of runner id that failed in a guest that answered nothing after it and is not lost by
// that, how long ago the first such removal of the runner failed: none of them judged its VM.
func (m *Machine) unjudgedFor(id string) time.Duration {
	now := m.now()
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.unjudged == nil {
		m.unjudged = map[string]time.Time{}
	}
	if _, failed := m.unjudged[id]; !failed {
		m.unjudged[id] = now
	}
	return now.Sub(m.unjudged[id])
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

// Remove is githubrunner.Machine: it ends runner id's job and removes its folders in the VM, and its record. A removal
// that fails, in whatever way, while the guest answers spends the VM, as one that leaves a process of the job does: the
// runner is forgotten all the same, no runner starts in the VM any more, and it goes once none of its runners is left;
// what the removal could not clean goes with it. Only a guest that does not answer keeps the runner's record: its VM is
// then lost once it stopped, or stayed silent for GuestWait (lostVM). A guest that answers the listing between two
// removals is never silent that long, and a job, an administrator in it, can make one that does: so a VM whose guest
// ended no removal of the runner for GuestWait, counted from the first that failed so, is lost as well, whatever else
// it answered. Whether a VM that is neither goes is Symphony's to say (Keep, settle). A runner removed whole is no
// longer named by its VM's record: it is remembered as a past runner of its repository's (left).
func (m *Machine) Remove(ctx context.Context, id string) error {
	if err := m.recover(ctx); err != nil {
		return err
	}
	m.mu.Lock()
	kept, held := m.runners[id]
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
	whole := false
	if vm != nil && kept.in(vm) && vm.uid != "" {
		_, err := m.asRoot(ctx, vm.name, nil, removeScript, "remove", vm.uid, vm.jobs(), id, strconv.Itoa(kept.Slot))
		switch {
		case err == nil:
			m.heard(vm)
			whole = true
		case ctx.Err() != nil:
			return fmt.Errorf("GitHub runner %s's removal from its job VM was cut short: %w", id, err)
		case m.answers(ctx, vm):
			why := "a removal failed in it"
			if strings.Contains(err.Error(), "exit status 3") {
				why = "a removal left a process in it"
			}
			if _, failure := m.spend(vm, why, false); failure != nil {
				return fmt.Errorf("GitHub runner %s could not be removed from its job VM (%w), and the VM could not be recorded as spent: %w", id, err, failure)
			}
			m.logf("GitHub runner %s could not be removed from the job VM %s (%s), which goes once none of its runners is left: %v", id, vm.name, why, err)
		default:
			if _, gone := m.lostVM(ctx, vm, err); !gone {
				failing := m.unjudgedFor(id)
				if failing < m.GuestWait {
					return fmt.Errorf("GitHub runner %s could not be removed from its job VM, whose guest does not answer: %w", id, err)
				}
				m.lose(ctx, vm, fmt.Sprintf("Its job VM ended no removal of GitHub runner %s for %s, whatever else its guest answered: %s", id, failing.Round(time.Second), err.Error()))
			}
		}
	}
	m.forgetListed()
	m.mu.Lock()
	if whole {
		m.left(vm, id)
	}
	err := m.forget(id)
	m.mu.Unlock()
	m.settle(ctx)
	return err
}

// answers is whether vm's guest runs a command now: a removal that failed in a guest that answers failed by itself.
func (m *Machine) answers(ctx context.Context, vm *jobVM) bool {
	if _, err := m.inGuest(ctx, vm.name, "/usr/bin/true"); err != nil {
		return false
	}
	m.heard(vm)
	return true
}
