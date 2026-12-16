//go:build !windows

package desktop

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"slices"
	"strings"
	"time"
)

// LaunchdJob is one job of the desktop user's launchd: its label, the plist it was loaded from (or who
// submitted it, as launchd says it: "(submitted by launchctl.123)") and the program it runs, "" when
// launchd does not say.
type LaunchdJob struct {
	Label, Path, Program string
}

// Launchd is the desktop user's launchd. An app may register a job with it, which starts the app again each
// time it is ended: the job is unloaded first, or a sweep never ends.
type Launchd interface {
	// Labels are the labels of every job loaded now.
	Labels(ctx context.Context) ([]string, error)
	// Describe is the job of label, false when it is not loaded any more.
	Describe(ctx context.Context, label string) (LaunchdJob, bool, error)
	// Unload stops job and has launchd forget it, at the user's next login too.
	Unload(ctx context.Context, job LaunchdJob) error
}

// launchdWithin bounds what one sweep asks of launchd.
const launchdWithin = 10 * time.Second

// hostFolders hold the plists only the system and an administrator write: their jobs are no pass's.
var hostFolders = []string{"/System/", "/Library/"}

// jobsFile keeps the labels that were loaded when the desktop was last taken, beside the lock, so an agent
// started again knows them too.
func (s *Sessions) jobsFile() string { return s.Lock.Path + ".launchd-jobs" }

// rememberJobs records the jobs loaded before a pass or a desktop job opens anything: those loaded later
// are its own (unloadJobs).
func (s *Sessions) rememberJobs() {
	if s.Launchd == nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), launchdWithin)
	defer cancel()
	labels, err := s.Launchd.Labels(ctx)
	if err == nil {
		var data []byte
		if data, err = json.Marshal(labels); err == nil {
			err = os.WriteFile(s.jobsFile(), data, 0o600)
		}
	}
	if err != nil {
		s.forgetJobs()
		s.logf("desktop: the launchd jobs of %s at the take are not known: %v", s.User, err)
	}
}

// forgetJobs drops the record: what is loaded while no one holds the desktop is no pass's.
func (s *Sessions) forgetJobs() {
	if err := os.Remove(s.jobsFile()); err != nil && !errors.Is(err, os.ErrNotExist) {
		s.logf("desktop: the record of %s's launchd jobs: %v", s.User, err)
	}
}

// unloadJobs unloads the launchd jobs what held the desktop left: each one that was not loaded when it took
// it, and each whose plist or program is where runs put theirs (RunFolders), whenever it was loaded. The
// system's and an administrator's are left. One that could not be unloaded is logged: the app it starts
// again keeps the desktop, named (sweep).
func (s *Sessions) unloadJobs() {
	if s.Launchd == nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), launchdWithin)
	defer cancel()
	labels, err := s.Launchd.Labels(ctx)
	if err != nil {
		s.logf("desktop: the launchd jobs of %s could not be listed: %v", s.User, err)
		return
	}
	var before []string
	data, err := os.ReadFile(s.jobsFile())
	known := err == nil && json.Unmarshal(data, &before) == nil
	for _, label := range labels {
		if slices.Contains(before, label) || (!known && strings.HasPrefix(label, "com.apple.")) {
			continue
		}
		job, loaded, err := s.Launchd.Describe(ctx, label)
		if err == nil && loaded && (s.inRunFolder(job.Path) || s.inRunFolder(job.Program) || (known && !job.ofTheHost())) {
			if err = s.Launchd.Unload(ctx, job); err == nil {
				s.logf("desktop: unloaded launchd job %s of %s, loaded by what held the desktop (%s, program %s)", label, s.User, job.Path, job.Program)
			}
		}
		if err != nil {
			s.logf("desktop: launchd job %s of %s could not be unloaded: %v", label, s.User, err)
		}
	}
}

// ofTheHost: the plist is the system's or an administrator's, or the system itself submitted a program of
// its own (an app of the system opened since).
func (j LaunchdJob) ofTheHost() bool {
	if strings.HasPrefix(j.Path, "/") {
		return slices.ContainsFunc(hostFolders, func(folder string) bool { return strings.HasPrefix(j.Path, folder) })
	}
	return systemExecutable(j.Program) && !strings.Contains(j.Path, "launchctl")
}
