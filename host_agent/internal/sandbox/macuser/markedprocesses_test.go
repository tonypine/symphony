//go:build !windows

package macuser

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
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/desktop"
	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

// A browser the sandbox user's adapter started detached is ended by its session's mark, with what it started,
// and nothing else of the user is; one that outlives its KILL is named.
func TestWhatAnAdapterStartedDetachedIsEndedByItsSessionsMark(t *testing.T) {
	f := newFixture(t)
	user := account{name: "symphony-sbx-sy-1", uid: "501"}
	listing := filepath.Join(f.state, "ps")
	list := func(lines ...string) {
		if err := os.WriteFile(listing, []byte(strings.Join(lines, "\n")+"\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	const browser, renderer, others = "  71     1 S    /tmp/chromium --headless HOME=/h SYMPHONY_UI_SESSION=mine", "  72    71 S    /tmp/chromium --type=renderer",
		"  73     1 S    /tmp/chromium --headless SYMPHONY_UI_SESSION=mine-too\n  74     1 Z    (sh) SYMPHONY_UI_SESSION=mine\n  bad line here now"
	list(browser, renderer, others)
	var killed []int
	f.driver.Signal = func(pid int, _ syscall.Signal) error {
		killed = append(killed, pid)
		// The browser goes first; its child, no one's any more, after.
		if list("  72     1 S    /tmp/chromium --type=renderer", others); len(killed) > 2 {
			list(others)
		}
		return nil
	}
	if err := f.driver.endMarkedProcesses(user, "SYMPHONY_UI_SESSION=mine"); err != nil {
		t.Fatal(err)
	}
	slices.Sort(killed)
	if killed = slices.Compact(killed); !slices.Equal(killed, []int{71, 72}) {
		t.Fatalf("killed %v", killed)
	}

	within := killedWithin
	killedWithin = 50 * time.Millisecond
	t.Cleanup(func() { killedWithin = within })
	list(browser)
	f.driver.Signal = func(int, syscall.Signal) error { return syscall.ESRCH }
	if err := f.driver.endMarkedProcesses(user, "SYMPHONY_UI_SESSION=mine"); err == nil || err.Error() != "pid 71 (/tmp/chromium) of symphony-sbx-sy-1 still running 50ms after SIGKILL" {
		t.Fatalf("%v", err)
	}
	f.driver.Signal = func(int, syscall.Signal) error { return syscall.EPERM }
	if err := f.driver.endMarkedProcesses(user, "SYMPHONY_UI_SESSION=mine"); !errors.Is(err, syscall.EPERM) {
		t.Fatalf("%v", err)
	}
}

// The system's own ps shows the mark of a process in a session of its own.
func TestThisMacsProcessListShowsTheMark(t *testing.T) {
	f := newFixture(t)
	f.driver.Tools.Ps = "/bin/ps"
	mark := uisession.SessionMark + "=" + uisession.NewSessionMark()
	command := exec.Command(os.Args[0], "-test.run=^TestSleepsForAnother$")
	command.Env = []string{mark, "SLEEPS_FOR_ANOTHER=1"}
	command.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := command.Start(); err != nil {
		t.Fatal(err)
	}
	ended := make(chan struct{})
	go func() { _ = command.Wait(); close(ended) }()
	t.Cleanup(func() { _ = command.Process.Kill() })
	if err := f.driver.endMarkedProcesses(account{name: "me", uid: strconv.Itoa(os.Getuid())}, mark); err != nil {
		t.Fatal(err)
	}
	select {
	case <-ended:
	case <-time.After(5 * time.Second):
		t.Fatal("the process still runs")
	}
}

// launchdDomain answers launchctl for a domain of the jobs given, label to what launchctl says of it.
func launchdDomain(t *testing.T, f *fixture, jobs map[string]string) (calls string) {
	t.Helper()
	calls = filepath.Join(f.state, "launchd-calls")
	script := "#!/bin/sh\necho \"$*\" >> '" + calls + "'\ncase \"$*\" in\n\"print gui/502\") printf 'gui/502 = {\\n\\tservices = {\\n"
	for label := range jobs {
		script += "\\t\\t 12 - \\t" + label + "\\n"
	}
	script += "\\t}\\n\\tdisabled services = {\\n\\t\\tx => y z\\n\\t}\\n}\\n' ;;\n"
	for label, says := range jobs {
		script += fmt.Sprintf("\"print gui/502/%s\") printf '%s' ;;\n", label, says)
	}
	script += "bootout*) ;;\n*) echo 'Could not find service' >&2; exit 113 ;;\nesac\n"
	if err := os.WriteFile(f.driver.Tools.Launchctl, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	return calls
}

// The desktop user's jobs are read and unloaded with launchctl, in that user's domain; the plist an app left in
// the user's LaunchAgents goes, so the next login does not load it.
func TestTheDesktopUsersLaunchdIsAskedWithLaunchctl(t *testing.T) {
	f := newFixture(t)
	agents := filepath.Join(f.driver.HomeRoot, DesktopUser, "Library", "LaunchAgents")
	if err := os.MkdirAll(agents, 0o755); err != nil {
		t.Fatal(err)
	}
	plist := filepath.Join(agents, "a.plist")
	if err := os.WriteFile(plist, nil, 0o644); err != nil {
		t.Fatal(err)
	}
	calls := launchdDomain(t, f, map[string]string{"com.example.a": "{\\n\\tpath = " + plist + "\\n\\tprogram = /opt/a b\\n\\tpid = 3\\n}\\n"})
	launchd := desktopLaunchd{driver: f.driver}
	if labels, err := launchd.Labels(context.Background()); err != nil || !slices.Equal(labels, []string{"com.example.a"}) {
		t.Fatalf("%v %v", labels, err)
	}
	job, loaded, err := launchd.Describe(context.Background(), "com.example.a")
	if err != nil || !loaded || job != (desktop.LaunchdJob{Label: "com.example.a", Path: plist, Program: "/opt/a b"}) {
		t.Fatalf("%+v %v %v", job, loaded, err)
	}
	if _, loaded, err := launchd.Describe(context.Background(), "gone"); loaded || err != nil {
		t.Fatalf("%v %v", loaded, err)
	}
	if err := launchd.Unload(context.Background(), job); err != nil {
		t.Fatal(err)
	}
	if said, _ := os.ReadFile(calls); !strings.Contains(string(said), "bootout gui/502/com.example.a\n") {
		t.Fatalf("%s", said)
	}
	if _, err := os.Stat(plist); !os.IsNotExist(err) {
		t.Fatal("the plist is still there")
	}
	// A job from elsewhere keeps its plist: only the domain forgets it.
	if err := launchd.Unload(context.Background(), desktop.LaunchdJob{Label: "b", Path: filepath.Join(f.state, "ps")}); err != nil {
		t.Fatal(err)
	}
	if f.driver.sessions().Launchd == nil {
		t.Fatal("the desktop's sessions do not know launchd")
	}
}

// TestSleepsForAnother is the process TestThisMacsProcessListShowsTheMark ends: a system program's
// environment (/bin/sleep's) is not shown.
func TestSleepsForAnother(t *testing.T) {
	if os.Getenv("SLEEPS_FOR_ANOTHER") == "" {
		t.Skip("run by another test")
	}
	time.Sleep(time.Minute)
}
