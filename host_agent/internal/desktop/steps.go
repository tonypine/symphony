//go:build !windows

package desktop

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/beneath"
)

// A GitHub job's step at the desktop runs a repository's own code as the desktop user, which a sweep alone does not end: it
// spares every program of the system's (/bin/sh, python3), and a process of one would outlive the step with the desktop
// user's reach, into the next repository's step. So what the user runs, its launchd jobs and its LaunchAgents are recorded
// when the step opens (OpenStep), and whatever is new at its end is the step's, wherever its program is: every sweep ends it
// (sweep), and the record goes only once it is all gone. Until then each take is refused, as for a process that will not end.
//
// A job and a LaunchAgents file are told by what they are, not by name: a step may load its own program under a label that
// was loaded at its open, or rewrite a plist that was there. Each job is recorded as launchd describes it (LaunchdJob.sameAs),
// and each file's bytes, so one the step changed is undone and the file put back.

// stepRecord is what the desktop user had when a step opened, and the boot it opened in.
type stepRecord struct {
	Boot         string    `json:"boot"`
	Processes    []Process `json:"processes"`
	Launchd      []string  `json:"launchd"`
	LaunchAgents []string  `json:"launch_agents"`
	// LaunchdJobs are the jobs loaded at the open as launchd described them, and LaunchAgentFiles the bytes of each file of
	// the LaunchAgents; both nil in a record an agent before them wrote, which is then read by names alone.
	LaunchdJobs      map[string]LaunchdJob `json:"launchd_jobs,omitempty"`
	LaunchAgentFiles map[string][]byte     `json:"launch_agent_files,omitempty"`

	// earlierBoot: the host restarted since, which ended every process the step left; its pids name others now.
	earlierBoot bool
}

// stepFile keeps the record where an agent started again, after a restart too, finds it (StepRecordPath), so it ends what
// the step of the one before it left; beside the lock when no such place is set.
func (s *Sessions) stepFile() string {
	if s.StepRecordPath != "" {
		return s.StepRecordPath
	}
	return s.Lock.Path + ".step"
}

func (s *Sessions) boot() (string, error) {
	if s.Boot != nil {
		return s.Boot()
	}
	return bootID()
}

// OpenStep records what the desktop user runs, the jobs its launchd has, and what its LaunchAgents hold, once a step holds the
// desktop and before it opens anything. Its error refuses the step: what it left could not be told, so not ended.
func (s *Sessions) OpenStep() error {
	if s.Processes == nil {
		return errors.New("a step needs the desktop user's processes listed: " + notListed)
	}
	ctx, cancel := context.WithTimeout(context.Background(), stepLookWithin)
	defer cancel()
	var record stepRecord
	var err error
	if record.Boot, err = s.boot(); err != nil {
		return err
	}
	if record.Processes, err = s.Processes(ctx); err != nil {
		return fmt.Errorf("the processes of %s: %w", s.User, err)
	}
	if s.Launchd != nil {
		if record.Launchd, err = s.Launchd.Labels(ctx); err != nil {
			return fmt.Errorf("the launchd jobs of %s: %w", s.User, err)
		}
		record.LaunchdJobs = map[string]LaunchdJob{}
		for _, label := range record.Launchd {
			job, loaded, err := s.Launchd.Describe(ctx, label)
			if err != nil {
				return fmt.Errorf("the launchd job %s of %s: %w", label, s.User, err)
			}
			if loaded {
				record.LaunchdJobs[label] = job
			}
		}
	}
	if record.LaunchAgents, err = s.launchAgents(); err != nil {
		return err
	}
	record.LaunchAgentFiles = map[string][]byte{}
	for _, name := range record.LaunchAgents {
		if record.LaunchAgentFiles[name], err = s.readLaunchAgent(name); err != nil {
			return fmt.Errorf("%s, in the LaunchAgents of %s: %w", name, s.User, err)
		}
	}
	data, err := json.Marshal(record)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(s.stepFile()), 0o700); err != nil {
		return fmt.Errorf("the folder of the record of a step at the desktop: %w", err)
	}
	return os.WriteFile(s.stepFile(), data, 0o600)
}

// readStep is the record of the step that opened last and is not ended yet, nil for none. One from an earlier boot keeps no
// processes: the restart ended them.
func (s *Sessions) readStep() (*stepRecord, error) {
	data, err := os.ReadFile(s.stepFile())
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	var record stepRecord
	if err == nil {
		err = json.Unmarshal(data, &record)
	}
	if err != nil {
		return nil, fmt.Errorf("the record of the last step at the desktop: %w", err)
	}
	boot, err := s.boot()
	if err != nil {
		return nil, err
	}
	if record.Boot != boot {
		s.logf("desktop: the record of the last step at the desktop is from an earlier boot, %s; this one is %s, started %s", record.Boot, boot, bootStarted())
		record.Processes, record.earlierBoot = nil, true
	}
	return &record, nil
}

// newSince is whether process is not one the desktop user ran when the step opened: a pid used again by another program is
// new. After a restart none is the step's.
func (r *stepRecord) newSince(process Process) bool {
	return r.tracksProcesses() && !slices.Contains(r.Processes, process)
}

// tracksProcesses: the step opened in this boot, so the processes it left may still run.
func (r *stepRecord) tracksProcesses() bool { return r != nil && !r.earlierBoot }

// keptAliveSinceBefore is whether process, which came back each time it was ended, is a program launchd keeps alive in the
// desktop user's session and not the step's: launchd runs it now (running, its jobs by pid) under a job that is as it was at
// the step's open, and its program is not the system's (a step may run /bin/sh) nor where runs put theirs. A record without
// jobs, an agent's before them, asks only that its program ran at the open.
func (r *stepRecord) keptAliveSinceBefore(process Process, inRunFolder func(string) bool, running map[int]LaunchdJob) bool {
	if systemExecutable(process.Path) || inRunFolder(process.Path) {
		return false
	}
	if r.LaunchdJobs == nil {
		return slices.ContainsFunc(r.Processes, func(was Process) bool { return was.Path == process.Path })
	}
	job, found := running[process.PID]
	was, recorded := r.LaunchdJobs[job.Label]
	return found && recorded && was.sameAs(job)
}

// launchdJobsByPID are the desktop user's jobs that run a program now, by its pid.
func (s *Sessions) launchdJobsByPID() (map[int]LaunchdJob, error) {
	running := map[int]LaunchdJob{}
	if s.Launchd == nil {
		return running, nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), stepLookWithin)
	defer cancel()
	labels, err := s.Launchd.Labels(ctx)
	if err != nil {
		return nil, fmt.Errorf("the launchd jobs of %s could not be listed: %w", s.User, err)
	}
	for _, label := range labels {
		job, loaded, err := s.Launchd.Describe(ctx, label)
		if err != nil {
			return nil, fmt.Errorf("the launchd job %s of %s: %w", label, s.User, err)
		}
		if loaded && job.PID > 0 {
			running[job.PID] = job
		}
	}
	return running, nil
}

// stepLookWithin bounds one look at what the desktop user has: every launchd job described, and the LaunchAgents read.
const stepLookWithin = time.Minute

// launchAgentLimit is the most a LaunchAgents file may hold for a step to open: its bytes are kept in the record.
const launchAgentLimit = 1 << 20

// undoStep unloads the launchd jobs the step loaded, whoever's program they run (the system's are no exception: a step may
// submit /bin/sh), and puts the LaunchAgents back as they were: what the step added goes, and what it rewrote or removed is
// written back, so nothing of it starts at the next login. A job is the step's when it was not loaded at the open, or is not
// as it was then, unless its plist is the host's; and in any boot when it was loaded from a plist the step added or changed.
// Its error says what is left.
//
// After a restart, what the step submitted is gone, and the login loaded jobs that were not loaded when it opened (an app's
// own, a person's): only one from a plist the step added or changed is its.
func (s *Sessions) undoStep(record *stepRecord) error {
	names, err := s.launchAgents()
	if err != nil {
		return err
	}
	added := slices.DeleteFunc(slices.Clone(names), func(name string) bool { return slices.Contains(record.LaunchAgents, name) })
	changed := s.changedLaunchAgents(record)
	folder := filepath.Join(s.LaunchAgents...)
	var stepPlists []string
	for _, name := range append(slices.Clone(added), changed...) {
		stepPlists = append(stepPlists, filepath.Join(folder, name))
	}
	var errs []error
	if s.Launchd != nil {
		ctx, cancel := context.WithTimeout(context.Background(), stepLookWithin)
		defer cancel()
		labels, err := s.Launchd.Labels(ctx)
		if err != nil {
			return fmt.Errorf("the launchd jobs of %s could not be listed: %w", s.User, err)
		}
		for _, label := range labels {
			if !record.mayHaveLoaded(label, len(stepPlists) > 0) {
				continue
			}
			job, loaded, err := s.Launchd.Describe(ctx, label)
			if err == nil && loaded && record.loaded(job, stepPlists) {
				if err = s.Launchd.Unload(ctx, job); err == nil {
					s.logf("desktop: unloaded launchd job %s of %s, loaded by a step (%s, program %s)", label, s.User, job.Path, job.Program)
				}
			}
			if err != nil {
				errs = append(errs, fmt.Errorf("launchd job %s of %s, loaded by a step, could not be unloaded: %w", label, s.User, err))
			}
		}
	}
	for _, name := range added {
		if err := s.removeLaunchAgent(name); err != nil {
			errs = append(errs, fmt.Errorf("%s, put in the LaunchAgents of %s by a step: %w", name, s.User, err))
		} else {
			s.logf("desktop: removed %s, put in the LaunchAgents of %s by a step", name, s.User)
		}
	}
	for _, name := range changed {
		if err := s.putLaunchAgentBack(name, record.LaunchAgentFiles[name]); err != nil {
			errs = append(errs, fmt.Errorf("%s, changed in the LaunchAgents of %s by a step, could not be put back: %w", name, s.User, err))
		} else {
			s.logf("desktop: put back %s, changed in the LaunchAgents of %s by a step", name, s.User)
		}
	}
	s.loadAgain(record, changed)
	return errors.Join(errs...)
}

// loadAgain loads again, as it was at the step's open, each job that is not loaded now and whose plist is as it was then: one
// of the host's the step booted out (in the step's boot: a login loads those), and one from a LaunchAgents file put back
// (putBack), at once rather than at the next login. One that cannot be loaded again is logged: it is not what the step left
// running, so it does not keep the desktop.
func (s *Sessions) loadAgain(record *stepRecord, putBack []string) {
	if s.Launchd == nil || len(record.LaunchdJobs) == 0 {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), stepLookWithin)
	defer cancel()
	folder := filepath.Join(s.LaunchAgents...)
	labels := slices.Sorted(maps.Keys(record.LaunchdJobs))
	for _, label := range labels {
		job := record.LaunchdJobs[label]
		fromPutBack := slices.ContainsFunc(putBack, func(name string) bool { return job.Path == filepath.Join(folder, name) })
		if !fromPutBack && (record.earlierBoot || !job.fromHostPlist()) {
			continue
		}
		_, loaded, err := s.Launchd.Describe(ctx, label)
		if err == nil && loaded {
			continue
		}
		if err == nil {
			err = s.Launchd.Load(ctx, job)
		}
		if err != nil {
			s.logf("desktop: launchd job %s of %s, unloaded by a step, could not be loaded again: %v", label, s.User, err)
		} else {
			s.logf("desktop: loaded launchd job %s of %s again, unloaded by a step (%s)", label, s.User, job.Path)
		}
	}
}

// changedLaunchAgents are the files of the LaunchAgents at the open that are no longer as they were: rewritten, removed, or
// no longer read as a file.
func (s *Sessions) changedLaunchAgents(record *stepRecord) []string {
	var changed []string
	for name, was := range record.LaunchAgentFiles {
		if now, err := s.readLaunchAgent(name); err != nil || !bytes.Equal(now, was) {
			changed = append(changed, name)
		}
	}
	slices.Sort(changed)
	return changed
}

// mayHaveLoaded is whether the job of label may be the step's, before it is described: in the step's boot, one not loaded at
// the open, or any when jobs were recorded as they were; after a restart, any while the step left a plist.
func (r *stepRecord) mayHaveLoaded(label string, leftPlists bool) bool {
	if r.earlierBoot {
		return leftPlists
	}
	return r.LaunchdJobs != nil || leftPlists || !slices.Contains(r.Launchd, label)
}

// loaded is whether job, loaded now, is the step's (undoStep).
func (r *stepRecord) loaded(job LaunchdJob, stepPlists []string) bool {
	if slices.Contains(stepPlists, job.Path) {
		return true
	}
	if r.earlierBoot || job.fromHostPlist() {
		return false
	}
	if r.LaunchdJobs == nil {
		return !slices.Contains(r.Launchd, job.Label)
	}
	was, recorded := r.LaunchdJobs[job.Label]
	return !recorded || !was.sameAs(job)
}

// forgetStep drops the record once what the step left is gone.
func (s *Sessions) forgetStep() error {
	if err := os.Remove(s.stepFile()); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("the record of the last step at the desktop: %w", err)
	}
	return nil
}

// fromHostPlist: the job's plist is one only the system and an administrator write.
func (j LaunchdJob) fromHostPlist() bool {
	return slices.ContainsFunc(hostFolders, func(folder string) bool { return strings.HasPrefix(j.Path, folder) })
}

// launchAgents are the names in the user's LaunchAgents folder but folders, which launchd loads nothing from; none when there
// is no such folder. One reached through a link is refused: the user may put one anywhere.
func (s *Sessions) launchAgents() ([]string, error) {
	if len(s.LaunchAgents) == 0 {
		return nil, nil
	}
	folder, err := beneath.Open(s.LaunchAgents[0], s.LaunchAgents[1:]...)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("the LaunchAgents of %s: %w", s.User, err)
	}
	defer folder.Close()
	entries, err := folder.File().ReadDir(-1)
	if err != nil {
		return nil, fmt.Errorf("the LaunchAgents of %s: %w", s.User, err)
	}
	var names []string
	for _, entry := range entries {
		if !entry.IsDir() {
			names = append(names, entry.Name())
		}
	}
	return names, nil
}

// readLaunchAgent is the bytes of the LaunchAgents file name: a file of one name, through no link.
func (s *Sessions) readLaunchAgent(name string) ([]byte, error) {
	folder, err := beneath.Open(s.LaunchAgents[0], s.LaunchAgents[1:]...)
	if err != nil {
		return nil, err
	}
	defer folder.Close()
	return folder.Read(name, nil, launchAgentLimit)
}

// putLaunchAgentBack writes the LaunchAgents file name as it was, the folder's owner's, as launchd loads it.
func (s *Sessions) putLaunchAgentBack(name string, was []byte) error {
	folder, err := beneath.Open(s.LaunchAgents[0], s.LaunchAgents[1:]...)
	if err != nil {
		return err
	}
	defer folder.Close()
	owner, err := folder.Owner()
	if err != nil {
		return err
	}
	return folder.Replace(name, was, func(file *os.File) error { return file.Chown(owner, -1) })
}

func (s *Sessions) removeLaunchAgent(name string) error {
	folder, err := beneath.Open(s.LaunchAgents[0], s.LaunchAgents[1:]...)
	if err != nil {
		return err
	}
	defer folder.Close()
	return folder.Remove(name)
}
