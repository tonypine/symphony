//go:build !windows

package desktop

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

// Process is one process of the desktop user: its pid and the path of its executable.
type Process struct {
	PID  int
	Path string
}

// systemFolders hold the executables of the desktop user's login session (Finder, the Dock, the
// system's agents), which a pass never starts and never ends. /usr/local/ is not one: a user can
// write there (Homebrew), so a binary there, a Homebrew daemon of the desktop user included, is
// swept like any other.
var systemFolders = []string{"/System/", "/usr/", "/bin/", "/sbin/", "/Library/Apple/"}

const userFolderUnderSystem = "/usr/local/"

// leftoverStopGrace is how long a leftover process has between TERM and KILL, unless
// Sessions.LeftoverGrace says otherwise.
const leftoverStopGrace = 2 * time.Second

// leftoverPoll is how often the leftovers are listed again while they end.
var leftoverPoll = 100 * time.Millisecond

// UserProcesses lists user's processes, the agent's own left out: each one's pid and the path of
// its executable as the kernel holds it. argv[0] is the process's to choose (a relative name, or a
// system path it is not), so it never names the executable.
func UserProcesses(user string) func(ctx context.Context) ([]Process, error) {
	return func(ctx context.Context) ([]Process, error) {
		out, err := exec.CommandContext(ctx, "ps", "-U", user, "-o", "pid=").Output()
		if err != nil {
			return nil, err
		}
		return processesOf(parsePIDs(string(out)), os.Getpid(), execPath), nil
	}
}

// ExecutablePath is the path of pid's executable as the kernel holds it.
func ExecutablePath(pid int) (string, error) { return execPath(pid) }

// parsePIDs reads ps's one pid per line.
func parsePIDs(out string) []int {
	var pids []int
	for _, line := range strings.Split(out, "\n") {
		if pid, err := strconv.Atoi(strings.TrimSpace(line)); err == nil {
			pids = append(pids, pid)
		}
	}
	return pids
}

// processesOf resolves each pid's executable path, leaving out own and the pids whose path cannot
// be read (a process that ended since the listing).
func processesOf(pids []int, own int, pathOf func(pid int) (string, error)) []Process {
	var processes []Process
	for _, pid := range pids {
		if pid == own {
			continue
		}
		path, err := pathOf(pid)
		if err != nil || path == "" {
			continue
		}
		processes = append(processes, Process{PID: pid, Path: path})
	}
	return processes
}

// resolvedExecPath is the kernel's exec path as the sweep judges it: an absolute path with its
// symlinks resolved, or only cleaned when they cannot be (a binary deleted since its exec), so a
// path such as /System/../tmp/x names /tmp/x. A relative path, resolved against no known folder,
// is refused and its process left alone.
func resolvedExecPath(path string, resolve func(string) (string, error)) (string, error) {
	if !filepath.IsAbs(path) {
		return "", fmt.Errorf("exec path %q is not absolute", path)
	}
	if resolved, err := resolve(path); err == nil {
		return resolved, nil
	}
	return filepath.Clean(path), nil
}

// leftovers are the processes outside the login session: every one whose executable is not the
// system's. An app the adapter started through Launch Services is not in the adapter's process
// group, so the group's kill misses it; it is one of these.
func leftovers(processes []Process) []Process { return leftoversSince(processes, nil) }

// leftoversSince are the leftovers, and every process that is new since step opened, its program the system's or not.
func leftoversSince(processes []Process, step *stepRecord) []Process {
	var found []Process
	for _, process := range processes {
		if !systemExecutable(process.Path) || step.newSince(process) {
			found = append(found, process)
		}
	}
	return found
}

func systemExecutable(path string) bool {
	if strings.HasPrefix(path, userFolderUnderSystem) {
		return false
	}
	for _, folder := range systemFolders {
		if strings.HasPrefix(path, folder) {
			return true
		}
	}
	return false
}

// NotSwept is why a host ends and looks for none of the desktop user's processes: the account is not
// the agent's alone, so what else runs as it is a person's. Sessions.Processes answers it as its error.
type NotSwept struct{ Why string }

func (n NotSwept) Error() string { return n.Why }

// notListed is why a Sessions without Processes looks for nothing.
const notListed = "this host does not list its desktop user's processes"

// sweep ends the desktop user's leftover processes and checks that they are gone: TERM, then KILL for
// those still there after the grace. It runs when the agent starts, when a pass or a desktop job takes
// the desktop and before a pass gives it back, so no app of one (or of a pass whose agent died) lives
// on into the next ticket's home. Its error names each process still running after its KILL, each one
// that starts again under another pid every time it is ended, or why the processes could not be listed.
//
// One kept alive by launchd for the machine (a provisioned agent of the desktop user's) comes back too,
// and is no pass's. It is told from a pass's app by two facts: it came back before the pass opened
// anything (keptAlive, the paths a sweep at the take answered), and its program is not where runs and
// their apps put theirs (RunFolders). It is left, and logged, unless a step's record is kept (steps.go): what is new since
// the step is first stopped under every pid it takes, then killed, and anything still running then keeps the desktop.
//
// Once they are gone, what an adapter changed of the desktop itself and did not put back is (PutBack),
// whether it was killed or failed at it: its error is what is still not as it was, and holds the desktop
// as a process does.
//
// unswept says why something was not looked for (NotSwept, PutBack), "" when the sweep looked at all.
func (s *Sessions) sweep(keptAlive map[string]bool) (comeBack []Process, unswept string, err error) {
	s.sweeping.Lock()
	defer s.sweeping.Unlock()
	comeBack, unswept, err = s.endLeftovers(keptAlive)
	if err != nil || s.PutBack == nil {
		return comeBack, unswept, err
	}
	ctx, cancel := context.WithTimeout(context.Background(), putBackWithin)
	defer cancel()
	unchecked, err := s.PutBack(ctx)
	if unchecked != "" {
		s.logf("desktop: %s", unchecked)
		unswept = strings.TrimPrefix(unswept+"; "+unchecked, "; ")
	}
	return comeBack, unswept, err
}

// putBackWithin bounds Sessions.PutBack.
const putBackWithin = 15 * time.Second

func (s *Sessions) endLeftovers(keptAlive map[string]bool) (comeBack []Process, unswept string, err error) {
	if s.Processes == nil {
		return nil, notListed, nil
	}
	signal := s.Signal
	if signal == nil {
		signal = syscall.Kill
	}
	grace := s.LeftoverGrace
	if grace == 0 {
		grace = leftoverStopGrace
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*launchdWithin+grace+2*killedWithin+5*time.Second)
	defer cancel()
	step, err := s.readStep()
	if err != nil {
		return nil, "", err
	}
	defer func() {
		if step != nil && err == nil && unswept == "" {
			// Look at launchd again, now that nothing of the step runs: a job it loaded as it ended would start once launchd's
			// throttle passed, with nothing running at the last listing.
			if err = s.undoStep(step); err != nil {
				err = fmt.Errorf("what a step at the desktop left: %w", err)
				return
			}
			err = s.forgetStep()
		}
	}()
	list := func() ([]Process, error) {
		processes, err := s.Processes(ctx)
		if err != nil {
			return nil, err
		}
		return leftoversSince(processes, step), nil
	}
	left, err := list()
	var notSwept NotSwept
	if errors.As(err, &notSwept) {
		return nil, notSwept.Why, nil
	}
	if err != nil {
		return nil, "", s.notListable(err)
	}
	// First what would start them again.
	s.unloadJobs()
	if step != nil {
		if err := s.undoStep(step); err != nil {
			return nil, "", fmt.Errorf("what a step at the desktop left: %w", err)
		}
		if left, err = s.freezeStepLeftovers(left, step, signal, list); err != nil {
			return nil, "", err
		}
	}
	for _, process := range left {
		// A refused TERM is the KILL's to repeat, and its error is then said.
		_ = signal(process.PID, syscall.SIGTERM)
	}
	deadline := time.Now().Add(grace)
	for len(left) > 0 && time.Now().Before(deadline) {
		time.Sleep(leftoverPoll)
		if left, err = list(); err != nil {
			return nil, "", s.notListable(err)
		}
	}
	for range 2 {
		if len(left) == 0 {
			return nil, "", nil
		}
		if left, err = s.killAndCheck(left, signal, list); err != nil {
			return nil, "", err
		}
	}
	var others, passes []Process
	for _, process := range left {
		if s.inRunFolder(process.Path) || (keptAlive != nil && !keptAlive[process.Path]) {
			passes = append(passes, process)
		} else {
			others = append(others, process)
		}
	}
	if step.tracksProcesses() && len(others) > 0 {
		// While a step's record is kept, only a program launchd kept alive since before the step opened is left.
		running, err := s.launchdJobsByPID()
		if err != nil {
			return nil, "", err
		}
		var kept []Process
		for _, process := range others {
			if step.keptAliveSinceBefore(process, s.inRunFolder, running) {
				kept = append(kept, process)
			} else {
				passes = append(passes, process)
			}
		}
		others = kept
	}
	if len(passes) > 0 {
		return nil, "", startedAgain(passes)
	}
	if len(others) > 0 {
		s.logf("desktop: processes of %s that start again each time they are ended are left: %s", s.User, describe(others))
	}
	return others, "", nil
}

// freezeStepLeftovers ends what is new since step: it stops each such process, and lists again until a listing brings none it
// has not stopped, so none of them forks a child under another pid while they end; then it kills them (killAndCheck). One
// that still brings new pids after killedWithin outruns the stops: it is still running. It answers the leftovers listed
// last.
func (s *Sessions) freezeStepLeftovers(left []Process, step *stepRecord, signal func(int, syscall.Signal) error, list func() ([]Process, error)) ([]Process, error) {
	var stopped []Process
	deadline := time.Now().Add(killedWithin)
	for {
		var unstopped []Process
		for _, process := range left {
			if step.newSince(process) && !slices.Contains(stopped, process) {
				unstopped = append(unstopped, process)
			}
		}
		if len(unstopped) == 0 {
			break
		}
		if !time.Now().Before(deadline) {
			return nil, startedAgain(unstopped)
		}
		for _, process := range unstopped {
			// One gone since the listing leaves its children to the next listing; any other refusal is the KILL's to name.
			_ = signal(process.PID, syscall.SIGSTOP)
			stopped = append(stopped, process)
		}
		var err error
		if left, err = list(); err != nil {
			return nil, s.notListable(err)
		}
	}
	if len(stopped) == 0 {
		return left, nil
	}
	return s.killAndCheck(stopped, signal, list)
}

func startedAgain(processes []Process) error {
	return stillRunning(processes, describe(processes)+" still running: started again under another pid each time it was ended")
}

func (s *Sessions) notListable(err error) error {
	return uisession.NotChecked{Why: fmt.Sprintf("the processes of %s could not be listed: %v", s.User, err)}
}

func (s *Sessions) inRunFolder(path string) bool {
	return slices.ContainsFunc(s.RunFolders, func(folder string) bool { return strings.HasPrefix(path, folder) })
}

// SweepForJob ends what the desktop user still runs before a desktop job that has just taken the lock
// opens anything (Job.Sweep): its error refuses the job, as it refuses a pass. The function it answers runs
// at the job's end, before the lock is given back: the launchd jobs loaded during it are unloaded.
func (s *Sessions) SweepForJob() (ended func(), err error) {
	if _, _, err := s.sweep(nil); err != nil {
		return nil, fmt.Errorf("the desktop is still held: %w", err)
	}
	s.rememberJobs()
	return func() {
		s.sweeping.Lock()
		defer s.sweeping.Unlock()
		s.unloadJobs()
		s.forgetJobs()
	}, nil
}

// EndLeftovers ends what the desktop user still runs, for the holder of the lock.
func (s *Sessions) EndLeftovers() error {
	_, _, err := s.sweep(nil)
	return err
}

// SweepAtStart ends what a pass or a desktop job of an agent that died left on the desktop, before this
// agent gives it to anyone: what will not end keeps the desktop, named to every take, until it is gone.
// A lock held by another program (a CI job on this Mac) is left to it: the next take sweeps. It answers
// whether it looked.
func (s *Sessions) SweepAtStart(ctx context.Context) (looked bool) {
	release, err := s.Lock.Take(ctx, manifest.DesktopTurn{})
	if err != nil {
		s.logf("desktop: not swept at the agent's start: %v", err)
		return false
	}
	end := &passEnd{done: make(chan struct{})}
	s.finish("the agent's start", end, release)
	end.mu.Lock()
	defer end.mu.Unlock()
	return end.unswept == ""
}

// killedWithin is how long a process has to be gone once it was sent KILL.
var killedWithin = 5 * time.Second

// killAndCheck sends each process KILL and waits until none of them runs: its error names those that
// still do. It answers the leftovers listed last, which are others than these.
func (s *Sessions) killAndCheck(processes []Process, signal func(int, syscall.Signal) error, list func() ([]Process, error)) ([]Process, error) {
	refused := map[Process]error{}
	for _, process := range processes {
		if err := signal(process.PID, syscall.SIGKILL); err != nil && !errors.Is(err, syscall.ESRCH) {
			refused[process] = err
		}
	}
	deadline := time.Now().Add(killedWithin)
	for {
		left, err := list()
		if err != nil {
			return nil, s.notListable(err)
		}
		var still []Process
		for _, process := range processes {
			if slices.Contains(left, process) {
				still = append(still, process)
			}
		}
		if len(still) == 0 {
			return left, nil
		}
		if !time.Now().Before(deadline) {
			text := describe(still) + fmt.Sprintf(" still running %s after SIGKILL", killedWithin)
			for _, process := range still {
				if err := refused[process]; err != nil {
					text += fmt.Sprintf("; the signal to pid %d failed: %v", process.PID, err)
				}
			}
			return nil, stillRunning(still, text)
		}
		time.Sleep(leftoverPoll)
	}
}

func stillRunning(processes []Process, detail string) error {
	programs := make([]string, len(processes))
	for at, process := range processes {
		programs[at] = process.Path
	}
	return uisession.StillRunning{Programs: programs, Detail: detail}
}

// describe names processes: "Symphony (pid 12, /path/Symphony), ...".
func describe(processes []Process) string {
	named := make([]string, len(processes))
	for i, process := range processes {
		named[i] = fmt.Sprintf("%s (pid %d, %s)", filepath.Base(process.Path), process.PID, process.Path)
	}
	return strings.Join(named, ", ")
}
