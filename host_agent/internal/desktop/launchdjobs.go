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
// launchd does not say; the arguments and the environment it gives it ("NAME => value", in launchd's order); and the pid
// it runs the program under, 0 for none. All but the label and the pid are what the job is (sameAs).
type LaunchdJob struct {
	Label       string   `json:"label"`
	Path        string   `json:"path"`
	Program     string   `json:"program"`
	Arguments   []string `json:"arguments,omitempty"`
	Environment []string `json:"environment,omitempty"`
	PID         int      `json:"-"`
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
	// Load loads job again from its plist, in its domain.
	Load(ctx context.Context, job LaunchdJob) error
}

// sameAs is whether j is the job other is: the same plist, program, arguments and environment.
func (j LaunchdJob) sameAs(other LaunchdJob) bool {
	return j.Path == other.Path && j.Program == other.Program && slices.Equal(j.Arguments, other.Arguments) &&
		slices.Equal(j.Environment, other.Environment)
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
// it and is now. The system's and an administrator's are left. With no record of the take nothing is: who
// loaded a job is then not known, and it may be the user's own. One that could not be unloaded is logged: the app it starts
// again keeps the desktop, named (sweep).
func (s *Sessions) unloadJobs() {
	if s.Launchd == nil {
		return
	}
	var before []string
	data, err := os.ReadFile(s.jobsFile())
	if errors.Is(err, os.ErrNotExist) {
		return
	}
	if err == nil {
		err = json.Unmarshal(data, &before)
	}
	if err != nil {
		s.logf("desktop: the record of %s's launchd jobs: %v", s.User, err)
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), launchdWithin)
	defer cancel()
	labels, err := s.Launchd.Labels(ctx)
	if err != nil {
		s.logf("desktop: the launchd jobs of %s could not be listed: %v", s.User, err)
		return
	}
	for _, label := range labels {
		if slices.Contains(before, label) {
			continue
		}
		job, loaded, err := s.Launchd.Describe(ctx, label)
		if err == nil && loaded && !job.ofTheHost() {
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
