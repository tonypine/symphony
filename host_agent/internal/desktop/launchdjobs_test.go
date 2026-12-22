//go:build !windows

package desktop

import (
	"context"
	"errors"
	"log"
	"slices"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

// fakeLaunchd holds the desktop user's jobs, each of which starts its app again whenever it is ended.
type fakeLaunchd struct {
	mu       sync.Mutex
	jobs     []LaunchdJob
	unloaded []string
	fails    error
	pid      int
	// refused are labels whose unload fails; pidOf, when set, is the pid launchd runs a label's program under.
	refused map[string]bool
	pidOf   func(label string) int
	// loaded are the labels loaded again, in order; loadFails, when set, is why a load fails.
	loaded    []string
	loadFails error
}

func (l *fakeLaunchd) Load(_ context.Context, job LaunchdJob) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.loadFails != nil {
		return l.loadFails
	}
	l.loaded = append(l.loaded, job.Label)
	l.jobs = append(l.jobs, job)
	return nil
}

func (l *fakeLaunchd) load(jobs ...LaunchdJob) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.jobs = append(l.jobs, jobs...)
}

func (l *fakeLaunchd) Labels(context.Context) ([]string, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	var labels []string
	for _, job := range l.jobs {
		labels = append(labels, job.Label)
	}
	return labels, l.fails
}

func (l *fakeLaunchd) Describe(_ context.Context, label string) (LaunchdJob, bool, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	at := slices.IndexFunc(l.jobs, func(job LaunchdJob) bool { return job.Label == label })
	if at < 0 {
		return LaunchdJob{}, false, nil
	}
	job := l.jobs[at]
	if l.pidOf != nil {
		job.PID = l.pidOf(label)
	}
	return job, true, nil
}

func (l *fakeLaunchd) Unload(_ context.Context, unloaded LaunchdJob) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	if strings.HasPrefix(unloaded.Label, "stuck") || l.refused[unloaded.Label] {
		return errors.New("bootout: Input/output error")
	}
	l.unloaded = append(l.unloaded, unloaded.Label)
	l.jobs = slices.DeleteFunc(l.jobs, func(job LaunchdJob) bool { return job.Label == unloaded.Label })
	return nil
}

func (l *fakeLaunchd) processes(context.Context) ([]Process, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	var running []Process
	for at, job := range l.jobs {
		if job.Program != "" {
			running = append(running, Process{PID: 100*(at+1) + l.pid, Path: job.Program})
		}
	}
	return running, nil
}

func (l *fakeLaunchd) signal(int, syscall.Signal) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.pid++
	return nil
}

func launchdSessions(t *testing.T, launchd *fakeLaunchd) (*Sessions, *lockedBuffer) {
	t.Helper()
	sessions, logged := newSessions(t, "symphony-desktop"), &lockedBuffer{}
	sessions.Processes, sessions.Signal, sessions.Launchd = launchd.processes, launchd.signal, launchd
	sessions.LeftoverGrace, sessions.RunFolders = 10*time.Millisecond, []string{"/Users/symphony-sbx-"}
	sessions.Log = logTo(logged)
	return sessions, logged
}

var (
	provisioned = LaunchdJob{Label: "com.example.provisioned", Path: "/Users/symphony-desktop/Library/LaunchAgents/p.plist", Program: "/opt/provisioned"}
	passesJob   = LaunchdJob{Label: "com.example.app-agent", Path: "/Users/symphony-desktop/Library/LaunchAgents/a.plist", Program: "/opt/app-agent"}
)

// An app under test that loads an agent of its own is started again by launchd each time it is ended: the
// agent is unloaded at the pass's end, and the desktop given back. What was loaded before the pass is left.
func TestALaunchdJobLoadedDuringAPassIsUnloadedAtItsEnd(t *testing.T) {
	launchd := &fakeLaunchd{jobs: []LaunchdJob{provisioned}}
	sessions, _ := launchdSessions(t, launchd)
	session, err := sessions.Start(context.Background(), echoing("pass-1"))
	if err != nil {
		t.Fatal(err)
	}
	launchd.load(passesJob, LaunchdJob{Label: "com.apple.late", Path: "/System/Library/LaunchAgents/late.plist"},
		LaunchdJob{Label: "com.example.admin", Path: "/Library/LaunchAgents/admin.plist"},
		LaunchdJob{Label: "application.com.apple.TextEdit", Path: "(submitted by runningboardd.4)", Program: "/System/Applications/TextEdit.app/TextEdit"},
		LaunchdJob{Label: "submitted", Path: "(submitted by launchctl.9)", Program: "/bin/sh"})
	_ = session.Close()
	if unchecked, err := sessions.AwaitEnd(context.Background(), "pass-1"); unchecked != "" || err != nil {
		t.Fatalf("%q %v", unchecked, err)
	}
	if !slices.Equal(launchd.unloaded, []string{passesJob.Label, "submitted"}) {
		t.Fatalf("unloaded %v", launchd.unloaded)
	}
	// A job a person loads between passes is no pass's.
	launchd.load(LaunchdJob{Label: "com.example.person", Path: "/Users/symphony-desktop/Library/LaunchAgents/b.plist", Program: "/opt/b"})
	ended, err := sessions.SweepForJob()
	if err != nil {
		t.Fatal(err)
	}
	if len(launchd.unloaded) != 2 {
		t.Fatalf("unloaded %v", launchd.unloaded)
	}
	// A desktop job's own is unloaded at its end, and what a person loads after it is not the job's.
	launchd.load(LaunchdJob{Label: "jobs", Path: "/Users/symphony-desktop/Library/LaunchAgents/j.plist"})
	ended()
	launchd.load(LaunchdJob{Label: "after", Path: "/Users/symphony-desktop/Library/LaunchAgents/c.plist"})
	if _, err := sessions.SweepForJob(); err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(launchd.unloaded, []string{passesJob.Label, "submitted", "jobs"}) {
		t.Fatalf("unloaded %v", launchd.unloaded)
	}
}

// A job that was there at the take is no pass's, wherever its plist and program are: the desktop user's home is
// where a run's apps put theirs, and where the user's own are.
func TestALaunchdJobThatWasThereAtTheTakeIsLeft(t *testing.T) {
	standing := LaunchdJob{Label: "com.example.standing", Path: "/Users/symphony-desktop/Library/LaunchAgents/s.plist"}
	launchd := &fakeLaunchd{jobs: []LaunchdJob{standing}}
	sessions, _ := launchdSessions(t, launchd)
	sessions.RunFolders = append(sessions.RunFolders, "/Users/symphony-desktop/")
	for _, pass := range []string{"pass-1", "pass-2"} {
		session, err := sessions.Start(context.Background(), echoing(pass))
		if err != nil {
			t.Fatal(err)
		}
		_ = session.Close()
		if unchecked, err := sessions.AwaitEnd(context.Background(), pass); unchecked != "" || err != nil {
			t.Fatalf("%q %v", unchecked, err)
		}
	}
	if len(launchd.unloaded) != 0 {
		t.Fatalf("unloaded %v", launchd.unloaded)
	}
}

// The agent that started the pass died: the next one knows which jobs the pass loaded by the record of the take.
// Without one who loaded a job is not known, so none is unloaded.
func TestAnAgentStartedAgainUnloadsWhatThePassBeforeItLoaded(t *testing.T) {
	launchd := &fakeLaunchd{jobs: []LaunchdJob{provisioned}}
	before, _ := launchdSessions(t, launchd)
	before.rememberJobs()
	launchd.load(passesJob)
	after, _ := launchdSessions(t, launchd)
	after.Lock = &Lock{Path: before.Lock.Path, Holder: "the agent started again"}
	after.SweepAtStart(context.Background())
	if !slices.Equal(launchd.unloaded, []string{passesJob.Label}) || after.Lock.BlockedBy() != nil {
		t.Fatalf("unloaded %v, held by %v", launchd.unloaded, after.Lock.BlockedBy())
	}

	launchd.load(passesJob, LaunchdJob{Label: "run", Path: "/Users/symphony-sbx-sy-1/a.plist"})
	after.SweepAtStart(context.Background())
	if !slices.Equal(launchd.unloaded, []string{passesJob.Label}) {
		t.Fatalf("unloaded %v", launchd.unloaded)
	}
}

// A job that cannot be unloaded, or jobs that cannot be listed, are logged: its app keeps the desktop, named.
func TestALaunchdJobThatCannotBeUnloadedIsSaid(t *testing.T) {
	quickSweeps(t)
	launchd := &fakeLaunchd{}
	sessions, logged := launchdSessions(t, launchd)
	sessions.rememberJobs()
	launchd.load(LaunchdJob{Label: "stuck", Path: "/Users/symphony-sbx-sy-1/a.plist", Program: "/Users/symphony-sbx-sy-1/QA"})
	if _, err := sessions.SweepForJob(); err == nil || !strings.Contains(err.Error(), "/Users/symphony-sbx-sy-1/QA) still running") {
		t.Fatalf("%v", err)
	}
	if !strings.Contains(logged.String(), "launchd job stuck of symphony-desktop could not be unloaded: bootout: Input/output error") {
		t.Fatal(logged.String())
	}
	launchd.fails = errors.New("no domain")
	_, _ = sessions.SweepForJob()
	sessions.rememberJobs()
	for _, want := range []string{"could not be listed: no domain", "at the take are not known: no domain"} {
		if !strings.Contains(logged.String(), want) {
			t.Fatalf("no %q in %s", want, logged.String())
		}
	}
}

func logTo(buffer *lockedBuffer) *log.Logger { return log.New(buffer, "", 0) }
