//go:build !windows

package macuser

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/desktop"
	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

// existingUser is a user the fake host has.
func (f *fixture) existingUser(t *testing.T, name, uid string) account {
	t.Helper()
	if err := os.MkdirAll(filepath.Join(f.state, "users"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(f.state, "users", name), []byte(uid), 0o644); err != nil {
		t.Fatal(err)
	}
	return account{name: name, uid: uid}
}

// A browser the sandbox user's adapter started detached is ended by its session's mark, with what it started,
// and nothing else of the user is; one that outlives its KILL is named.
func TestWhatAnAdapterStartedDetachedIsEndedByItsSessionsMark(t *testing.T) {
	f := newFixture(t)
	user := f.existingUser(t, "symphony-sbx-sy-1", "501")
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
	if err := f.driver.endMarkedProcesses(user, "SYMPHONY_UI_SESSION=mine", nil); err != nil {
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
	if err := f.driver.endMarkedProcesses(user, "SYMPHONY_UI_SESSION=mine", nil); err == nil || err.Error() != "pid 71 (/tmp/chromium) of symphony-sbx-sy-1 still running 50ms after SIGKILL" {
		t.Fatalf("%v", err)
	}
	f.driver.Signal = func(int, syscall.Signal) error { return syscall.EPERM }
	if err := f.driver.endMarkedProcesses(user, "SYMPHONY_UI_SESSION=mine", nil); !errors.Is(err, syscall.EPERM) {
		t.Fatalf("%v", err)
	}
}

// macOS hides the environment of a system or restricted program. One that no process of the user's tells the
// parent of may be the session's: the end is then not checked, and it is named. One that ran before the session,
// one a process that shows its own started, and macOS's own services are no one's to name.
func TestAProcessWhoseEnvironmentIsHiddenIsSaidNotChecked(t *testing.T) {
	f := newFixture(t)
	user := f.existingUser(t, "symphony-sbx-sy-1", "501")
	list := func(lines ...string) {
		if err := os.WriteFile(filepath.Join(f.state, "ps"), []byte(strings.Join(lines, "\n")+"\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	const pid = 2000000000 // No process of this Mac has it: its program is the one listed.
	before, runner := fmt.Sprintf("%d 1 S /bin/before", pid), fmt.Sprintf("%d 1 S /opt/runner HOME=/h", pid+1)
	list(before, runner)
	known := f.driver.hiddenProcesses(user)
	list(before, runner, fmt.Sprintf("%d %d S /bin/zsh -c step", pid+2, pid+1), fmt.Sprintf("%d %d S /bin/sleep 9", pid+3, pid+2),
		// What launchd started for the host: a job of the user's whose plist the host holds, wherever its program
		// is, and an XPC service of the system's, which no domain of the user's lists.
		fmt.Sprintf("%d 1 S /System/Cryptexes/App/usr/libexec/agent", pid+4),
		fmt.Sprintf("%d 1 S /Library/Developer/PrivateFrameworks/A.framework/XPCServices/a.xpc/Contents/MacOS/a", pid+6))
	launchctl := func(path string) {
		script := fmt.Sprintf("#!/bin/sh\ncase \"$*\" in\n'print user/501') printf 'user/501 = {\\n\\tservices = {\\n\\t\\t %d - \\tcom.example.a\\n\\t}\\n}\\n' ;;\n"+
			"'print user/501/com.example.a') printf '{\\n\\tpath = %s\\n}\\n' ;;\n*) exit 113 ;;\nesac\n", pid+4, path)
		if err := os.WriteFile(f.driver.Tools.Launchctl, []byte(script), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	launchctl("/System/Volumes/Preboot/Cryptexes/App/System/Library/LaunchAgents/a.plist")
	if err := f.driver.endMarkedProcesses(user, "SYMPHONY_UI_SESSION=mine", known); err != nil {
		t.Fatalf("named %v", err)
	}
	// A job the pass loaded is not the host's, though the program it runs is.
	list(before, fmt.Sprintf("%d 1 S /bin/sh -c serve", pid+4))
	launchctl("/Users/symphony-sbx-sy-1/Library/LaunchAgents/a.plist")
	if err := f.driver.endMarkedProcesses(user, "SYMPHONY_UI_SESSION=mine", known); err == nil || !strings.Contains(err.Error(), fmt.Sprintf("pid %d (/bin/sh)", pid+4)) {
		t.Fatalf("named %v", err)
	}
	list(before, runner, fmt.Sprintf("%d 1 S /bin/sh -c serve", pid+5))
	err := f.driver.endMarkedProcesses(user, "SYMPHONY_UI_SESSION=mine", known)
	if want := fmt.Sprintf("macOS hides the environment of pid %d (/bin/sh) of symphony-sbx-sy-1, so whether the pass started it is not known", pid+5); !errors.As(err, new(uisession.NotChecked)) || err.Error() != want {
		t.Fatalf("%v", err)
	}
}

// A ps that refuses the call answers 1, as it does when the user runs nothing: no one looked.
func TestAProcessListThatWasRefusedIsSaidNotChecked(t *testing.T) {
	f := newFixture(t)
	user := f.existingUser(t, "symphony-sbx-sy-1", "501")
	ps := filepath.Join(f.state, "refusing-ps")
	for script, want := range map[string]string{"exit 1": "", "echo 'illegal option' >&2; exit 1": "illegal option"} {
		if err := os.WriteFile(ps, []byte("#!/bin/sh\n"+script+"\n"), 0o755); err != nil {
			t.Fatal(err)
		}
		f.driver.Tools.Ps = ps
		err := f.driver.endMarkedProcesses(user, "SYMPHONY_UI_SESSION=mine", nil)
		if (want == "") != (err == nil) || (err != nil && (!errors.As(err, new(uisession.NotChecked)) || !strings.Contains(err.Error(), want))) {
			t.Fatalf("%q: %v", script, err)
		}
	}
}

// ps refuses the uid of a user that was deleted: nothing runs as it. A user that could not be looked up was not
// looked at.
func TestADeletedUserRunsNothing(t *testing.T) {
	f := newFixture(t)
	user := account{name: "symphony-sbx-sy-1", uid: "501"}
	ps := filepath.Join(f.state, "refusing-ps")
	if err := os.WriteFile(ps, []byte("#!/bin/sh\necho \"ps: No ruser name or ID matches '501'\" >&2; exit 1\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	f.driver.Tools.Ps = ps
	if err := f.driver.endMarkedProcesses(user, "SYMPHONY_UI_SESSION=mine", nil); err != nil {
		t.Fatal(err)
	}
	if err := f.driver.killUserProcesses(context.Background(), user, ""); err != nil {
		t.Fatal(err)
	}

	id := filepath.Join(f.state, "killed-id")
	if err := os.WriteFile(id, []byte("#!/bin/sh\nkill -KILL $$\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	f.driver.Tools.ID = id
	for _, err := range []error{f.driver.endMarkedProcesses(user, "SYMPHONY_UI_SESSION=mine", nil), f.driver.killUserProcesses(context.Background(), user, "")} {
		if !errors.As(err, new(uisession.NotChecked)) || !strings.Contains(err.Error(), "id: signal: killed") {
			t.Fatalf("%v", err)
		}
	}
}

// This Mac's own ps hides the environment of /bin/sleep, left by a parent that ended: it is named.
func TestThisMacsHiddenOrphanIsNamed(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("macOS's own ps")
	}
	f := newFixture(t)
	f.driver.Tools.Ps = "/bin/ps"
	me := f.existingUser(t, "me", strconv.Itoa(os.Getuid()))
	known := f.driver.hiddenProcesses(me)
	mark := uisession.SessionMark + "=" + uisession.NewSessionMark()
	parent := exec.Command("/bin/sh", "-c", "/bin/sleep 60 >/dev/null 2>&1 & echo $!")
	parent.Env = []string{mark}
	parent.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	out, err := parent.Output()
	if err != nil {
		t.Fatal(err)
	}
	pid, err := strconv.Atoi(strings.TrimSpace(string(out)))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = syscall.Kill(pid, syscall.SIGKILL) })
	// Nothing known from before: launchd tells this Mac's own services by itself.
	f.driver.Tools.Launchctl = "/bin/launchctl"
	err = f.driver.endMarkedProcesses(me, mark, nil)
	if err != nil {
		for _, service := range []string{"/System/Library/", "/usr/libexec/", "/usr/sbin/"} {
			if strings.Contains(err.Error(), "("+service) {
				t.Errorf("a service of macOS is named: %v", err)
			}
		}
	}
	err = f.driver.endMarkedProcesses(me, mark, known)
	if !errors.As(err, new(uisession.NotChecked)) || !strings.Contains(err.Error(), fmt.Sprintf("pid %d (/bin/sleep)", pid)) {
		t.Fatalf("%v", err)
	}
}

// The system's own ps shows the mark of a process in a session of its own.
func TestThisMacsProcessListShowsTheMark(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("macOS's own ps")
	}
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
	me := f.existingUser(t, "me", strconv.Itoa(os.Getuid()))
	if err := f.driver.endMarkedProcesses(me, mark, f.driver.hiddenProcesses(me)); err != nil {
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
	// The user domain holds one job of its own.
	script += "\"print user/502\") printf 'user/502 = {\\n\\tservices = {\\n\\t\\t 0 - \\tcom.example.u\\n\\t}\\n}\\n' ;;\n"
	script += "\"print user/502/com.example.u\") printf '{\\n\\tpath = (submitted by launchctl.3)\\n}\\n' ;;\n"
	for label, says := range jobs {
		script += fmt.Sprintf("\"print gui/502/%s\") printf '%s' ;;\n", label, says)
	}
	script += "bootout*) ;;\n\"bootstrap gui/502 /Library/LaunchAgents/broken.plist\") echo 'Bootstrap failed: 5: Input/output error' >&2; exit 5 ;;\n" +
		"bootstrap*) ;;\n*) echo 'Could not find service' >&2; exit 113 ;;\nesac\n"
	if err := os.WriteFile(f.driver.Tools.Launchctl, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	return calls
}

// A job is told by what `launchctl print <domain>/<label>` says it is: its plist, program, arguments and own environment, and
// the pid it runs, not the environment it inherits from the session, which a login changes. (The shape is macOS 15's.)
func TestALaunchdJobIsReadAsLaunchctlPrintsIt(t *testing.T) {
	printed := "gui/502/org.cirruslabs.tart-guest-agent = {\n" +
		"\tactive count = 1\n" +
		"\tpath = /Library/LaunchAgents/org.cirruslabs.tart-guest-agent.plist\n" +
		"\ttype = LaunchAgent\n" +
		"\tstate = running\n\n" +
		"\tprogram = /opt/homebrew/bin/tart-guest-agent\n" +
		"\targuments = {\n\t\t/opt/homebrew/bin/tart-guest-agent\n\t\t--run-vdagent\n\t}\n\n" +
		"\tinherited environment = {\n\t\tSSH_AUTH_SOCK => /private/tmp/com.apple.launchd.x/Listeners\n\t}\n\n" +
		"\tdefault environment = {\n\t\tPATH => /usr/bin:/bin:/usr/sbin:/sbin\n\t}\n\n" +
		"\tenvironment = {\n\t\tPATH => /bin:/usr/bin\n\t\tXPC_SERVICE_NAME => org.cirruslabs.tart-guest-agent\n\t}\n\n" +
		"\tdomain = gui/502 [100005]\n" +
		"\tpid = 812\n" +
		"\tendpoints = {\n\t\t\"com.example.x\" = {\n\t\t\tport = 0x1\n\t\t}\n\t}\n" +
		"}\n"
	want := desktop.LaunchdJob{
		Label: "org.cirruslabs.tart-guest-agent", Path: "/Library/LaunchAgents/org.cirruslabs.tart-guest-agent.plist",
		Program: "/opt/homebrew/bin/tart-guest-agent", Arguments: []string{"/opt/homebrew/bin/tart-guest-agent", "--run-vdagent"},
		Environment: []string{"PATH => /bin:/usr/bin", "XPC_SERVICE_NAME => org.cirruslabs.tart-guest-agent"}, PID: 812,
	}
	if job := describedJob("org.cirruslabs.tart-guest-agent", printed); !reflect.DeepEqual(job, want) {
		t.Fatalf("%+v", job)
	}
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
	if labels, err := launchd.Labels(context.Background()); err != nil || !slices.Equal(labels, []string{"com.example.a", "user/502/com.example.u"}) {
		t.Fatalf("%v %v", labels, err)
	}
	job, loaded, err := launchd.Describe(context.Background(), "com.example.a")
	if err != nil || !loaded || !reflect.DeepEqual(job, desktop.LaunchdJob{Label: "com.example.a", Path: plist, Program: "/opt/a b", PID: 3}) {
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
	// One of the user domain is asked for there.
	user, loaded, err := launchd.Describe(context.Background(), "user/502/com.example.u")
	if err != nil || !loaded || user.Path != "(submitted by launchctl.3)" {
		t.Fatalf("%+v %v %v", user, loaded, err)
	}
	if err := launchd.Unload(context.Background(), user); err != nil {
		t.Fatal(err)
	}
	if said, _ := os.ReadFile(calls); !strings.Contains(string(said), "bootout user/502/com.example.u\n") {
		t.Fatalf("%s", said)
	}
	// A job unloaded by a step is loaded again from its plist into its domain, or says why not.
	if err := launchd.Load(context.Background(), desktop.LaunchdJob{Label: "com.example.h", Path: "/Library/LaunchAgents/h.plist"}); err != nil {
		t.Fatal(err)
	}
	if err := launchd.Load(context.Background(), desktop.LaunchdJob{Label: "user/502/com.example.u", Path: "/Library/LaunchAgents/u.plist"}); err != nil {
		t.Fatal(err)
	}
	if said, _ := os.ReadFile(calls); !strings.Contains(string(said), "bootstrap gui/502 /Library/LaunchAgents/h.plist\n") ||
		!strings.Contains(string(said), "bootstrap user/502 /Library/LaunchAgents/u.plist\n") {
		t.Fatalf("%s", said)
	}
	if err := launchd.Load(context.Background(), desktop.LaunchdJob{Label: "b", Path: "/Library/LaunchAgents/broken.plist"}); err == nil ||
		!strings.Contains(err.Error(), "launchctl bootstrap gui/502 /Library/LaunchAgents/broken.plist") || !strings.Contains(err.Error(), "Input/output error") {
		t.Fatalf("err = %v", err)
	}
	// A job from elsewhere keeps its plist: only the domain forgets it.
	if err := launchd.Unload(context.Background(), desktop.LaunchdJob{Label: "b", Path: filepath.Join(f.state, "ps")}); err != nil {
		t.Fatal(err)
	}
	f.driver.DesktopStepRecord = filepath.Join(f.state, "desktop-step.json")
	if sessions := f.driver.sessions(); sessions.Launchd == nil || sessions.StepRecordPath != f.driver.DesktopStepRecord {
		t.Fatal("the desktop's sessions do not know launchd, or where a step's record is kept")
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
