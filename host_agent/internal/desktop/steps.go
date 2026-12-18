//go:build !windows

package desktop

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/beneath"
)

// A GitHub job's step at the desktop runs a repository's own code as the desktop user, which a sweep alone does not end: it
// spares every program of the system's (/bin/sh, python3), and a process of one would outlive the step with the desktop
// user's reach, into the next repository's step. So what the user runs, its launchd jobs and its LaunchAgents are recorded
// when the step opens (OpenStep), and whatever is new at its end is the step's, wherever its program is: every sweep ends it
// (sweep), and the record goes only once it is all gone. Until then each take is refused, as for a process that will not end.

// stepRecord is what the desktop user had when a step opened, and the boot it opened in.
type stepRecord struct {
	Boot         string    `json:"boot"`
	Processes    []Process `json:"processes"`
	Launchd      []string  `json:"launchd"`
	LaunchAgents []string  `json:"launch_agents"`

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
	ctx, cancel := context.WithTimeout(context.Background(), launchdWithin)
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
	}
	if record.LaunchAgents, err = s.launchAgents(); err != nil {
		return err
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
// desktop user's session and not the step's: its program ran when the step opened, is not the system's (a step may run
// /bin/sh), and is not where runs put theirs.
func (r *stepRecord) keptAliveSinceBefore(process Process, inRunFolder func(string) bool) bool {
	return !systemExecutable(process.Path) && !inRunFolder(process.Path) &&
		slices.ContainsFunc(r.Processes, func(running Process) bool { return running.Path == process.Path })
}

// undoStep unloads the launchd jobs the step loaded, whoever's program they run (the system's are no exception: a step may
// submit /bin/sh), and removes what it added to the LaunchAgents, which would start at the next login. Its error says what is
// left.
//
// After a restart, what the step submitted is gone, and the login loaded jobs that were not loaded when it opened (an app's
// own, a person's): only a job loaded from a plist the step added to the LaunchAgents is its.
func (s *Sessions) undoStep(record *stepRecord) error {
	names, err := s.launchAgents()
	if err != nil {
		return err
	}
	added := slices.DeleteFunc(names, func(name string) bool { return slices.Contains(record.LaunchAgents, name) })
	var errs []error
	if s.Launchd != nil {
		ctx, cancel := context.WithTimeout(context.Background(), launchdWithin)
		defer cancel()
		labels, err := s.Launchd.Labels(ctx)
		if err != nil {
			return fmt.Errorf("the launchd jobs of %s could not be listed: %w", s.User, err)
		}
		for _, label := range labels {
			if !record.earlierBoot && slices.Contains(record.Launchd, label) || record.earlierBoot && len(added) == 0 {
				continue
			}
			job, loaded, err := s.Launchd.Describe(ctx, label)
			if err == nil && loaded && s.stepLoaded(record, job, added) {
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
	return errors.Join(errs...)
}

// stepLoaded is whether job, loaded now and not when the step opened, is the step's: in its boot, any but one from a plist of
// the host's; after a restart, one from a plist the step added to the LaunchAgents.
func (s *Sessions) stepLoaded(record *stepRecord, job LaunchdJob, added []string) bool {
	if !record.earlierBoot {
		return !job.fromHostPlist()
	}
	folder := filepath.Join(s.LaunchAgents...)
	return slices.ContainsFunc(added, func(name string) bool { return job.Path == filepath.Join(folder, name) })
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

func (s *Sessions) removeLaunchAgent(name string) error {
	folder, err := beneath.Open(s.LaunchAgents[0], s.LaunchAgents[1:]...)
	if err != nil {
		return err
	}
	defer folder.Close()
	return folder.Remove(name)
}
