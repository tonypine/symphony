//go:build darwin

package macuser

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"errors"
	"io"
	"log"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/githubrunner"
	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
)

// newGitHubJobs is a host's with stand-ins for macOS's tools; the job's program is run, a shell script. Each home is one the
// test's own user keeps.
func newGitHubJobs(t *testing.T, program string) (*GitHubJobs, *fixture) {
	t.Helper()
	f := newFixture(t)
	bin := filepath.Dir(f.driver.Tools.ID)
	for name, body := range map[string]string{
		// The desktop user's launchd domains hold no job; <root>/s/launchd-jobs, when there, holds the lines of one more.
		"launchctl": `case "$1" in print) printf '%s = {\n\tservices = {\n' "$2"; cat ` + f.state + `/launchd-jobs 2> /dev/null; printf '\t}\n}\n'; exit 0 ;; esac
# As as-user: the folder after --dir is entered (by the test's own user, as the desktop user would).
while [ $# -gt 0 ] && [ "$1" != -- ]; do [ "$1" = --dir ] && { cd "$2" || exit 1; }; shift; done; [ $# -gt 0 ] || exit 0; shift; exec "$@"`,
		"taskpolicy": `shift 2; exec "$@"`,
		"pfctl":      `echo "pfctl $*" >> ` + f.state + `/argv; [ "$3" = -f ] && cat > ` + f.state + `/rules; exit 0`,
	} {
		if err := os.WriteFile(filepath.Join(bin, name), []byte("#!/bin/sh\n"+body+"\n"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	f.driver.Tools.Pfctl, f.driver.Tools.Sysctl = filepath.Join(bin, "pfctl"), filepath.Join(bin, "sysctl")
	root := filepath.Dir(f.state)
	jobs := &GitHubJobs{Driver: f.driver, Root: filepath.Join(root, "github"), Programs: &runnerrelease.Cache{Root: filepath.Join(root, "programs")}, Log: log.New(io.Discard, "", 0),
		CheckFence: func(context.Context, *GitHubJobs, account) error { return nil }}
	// In the cache already, as it is after its first fetch (TestTheProgramIsGitHubsOwnAndChecked).
	folder := filepath.Join(jobs.Programs.Root, githubrunner.Version)
	if err := os.MkdirAll(folder, 0o755); err != nil {
		t.Fatal(err)
	}
	for name, text := range map[string]string{"run.sh": "#!/bin/sh\n" + program, ".sha256": githubrunner.MacDigest} {
		if err := os.WriteFile(filepath.Join(folder, name), []byte(text), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	return jobs, f
}

func ended(t *testing.T, jobs *GitHubJobs, id string) githubrunner.Found {
	t.Helper()
	for range 500 {
		found, err := jobs.List(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		for _, runner := range found {
			if runner.ID == id && !runner.Running {
				return runner
			}
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("%s did not end: it printed\n%s", id, readFrom(filepath.Join(jobs.folder(id), githubLog), 0))
	return githubrunner.Found{}
}

func TestAJobRunsInItsOwnAccountAndLeavesOnlyItsCaches(t *testing.T) {
	jobs, f := newGitHubJobs(t, `echo "configuration $ACTIONS_RUNNER_INPUT_JITCONFIG in $PWD"
mkdir _work && chmod 500 _work && echo kept > "$HOME/cache" && echo x > "$TMPDIR/t"
while [ ! -f `+"\"$HOME/go\""+` ]; do sleep 0.02; done
exit 4`)
	ctx := context.Background()
	if err := jobs.Prepare(ctx); err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{"rnr_1", "rnr_2"} {
		if err := jobs.Start(ctx, githubrunner.Start{ID: id, Repository: "web", Configuration: "secret"}); err != nil {
			t.Fatal(err)
		}
	}
	// Two at once are two accounts, and another agent knows that they run.
	after := &GitHubJobs{Driver: f.driver, Root: jobs.Root, Programs: jobs.Programs, Log: jobs.Log}
	if found, err := after.List(ctx); err != nil || len(found) != 2 || !found[0].Running || !found[1].Running {
		t.Fatalf("found %+v, err = %v", found, err)
	}
	first, second := filepath.Join(f.driver.HomeRoot, "symphony-gh-web-1"), filepath.Join(f.driver.HomeRoot, "symphony-gh-web-2")
	for _, home := range []string{first, second} {
		if info, err := os.Stat(home); err != nil || info.Mode().Perm() != 0o700 {
			t.Fatalf("%s: %v, %v", home, info, err)
		}
		if err := os.WriteFile(filepath.Join(home, "go"), nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	runner := ended(t, after, "rnr_1")
	if runner.Status != 4 || runner.Why == "" || !strings.Contains(runner.Output, "configuration secret in "+first+"/runner") {
		t.Fatalf("ended %+v", runner)
	}
	ended(t, after, "rnr_2")
	if argv := strings.Join(f.argv(t), "\n"); strings.Contains(argv, "secret") || !strings.Contains(argv, "ps -ww -U 501 -o pid=,stat=,command=") {
		t.Fatalf("argv\n%s", argv)
	}
	// The home names only the desktop user, and what a step of an earlier job left is the account's before the job.
	for _, home := range []string{first, second} {
		argv := f.argv(t)
		reset, given := slices.Index(argv, "chmod -N "+home), slices.Index(argv, "handover 502 to 501:501 "+home)
		if reset < 0 || given < reset || !slices.Contains(argv, "chmod +a "+f.driver.desktopInherited()[0]+" "+home) ||
			!slices.Contains(argv, "chmod +a "+f.driver.desktopInherited()[1]+" "+home) {
			t.Fatalf("%s:\n%s", home, strings.Join(argv, "\n"))
		}
		for _, line := range argv {
			if strings.HasPrefix(line, "chmod +a user:symphony-gh-") {
				t.Fatalf("an entry of the account's own: %q", line)
			}
		}
		// An earlier agent's entries in what the home holds are migrated at most once (none: a new account's home).
		name := filepath.Base(home)
		if count(argv, "exit 0 migrate "+name+" ") > 1 {
			t.Fatalf("%s migrated twice:\n%s", name, strings.Join(argv, "\n"))
		}
		if _, err := os.Stat(filepath.Join(f.driver.migrated(), name)); err != nil {
			t.Fatalf("%s is not marked migrated: %v", name, err)
		}
	}
	rules, _ := os.ReadFile(filepath.Join(f.state, "rules"))
	if !strings.Contains(string(rules), "192.168.0.0/16") || !strings.Contains(string(rules), "user { 501 501 502 }") || strings.Contains(string(rules), "tag") {
		t.Fatalf("rules\n%s", rules)
	}
	// The Mac's own ways in on the loopback, as a ticket's sandbox is kept from them: SSH, Kerberos, Remote Management and screen
	// sharing.
	for _, port := range []string{"22:22", "88:88", "3283:3283", "5900:5900"} {
		if !strings.Contains(string(rules), "to { 127.0.0.0/8 ::1 } port "+port+" user { 501 501 502 }") {
			t.Fatalf("no port %s in the rules\n%s", port, rules)
		}
	}
	for range 2 {
		if err := after.Remove(ctx, "rnr_1"); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := os.Stat(filepath.Join(first, "runner")); !os.IsNotExist(err) {
		t.Fatal("the work folder is left")
	}
	if kept, _ := os.ReadFile(filepath.Join(first, "cache")); string(kept) != "kept\n" {
		t.Fatal("the cache is gone")
	}
	// Its place is free again.
	if place, err := after.freePlace(); err != nil || place != 1 {
		t.Fatalf("place %d, err = %v", place, err)
	}
}

func TestARunnerSaysWhetherItTookAJobAndItsEndIsWaitedFor(t *testing.T) {
	jobs, f := newGitHubJobs(t, `echo "2026-12-18 20:37:50Z: Running job: build"
yes "what it says later" | head -n 5000
while [ ! -f "$HOME/go" ]; do sleep 0.02; done`)
	ctx, cancel := context.WithCancel(context.Background())
	if err := jobs.Start(ctx, githubrunner.Start{ID: "rnr_1", Repository: "web", Configuration: "secret"}); err != nil {
		t.Fatal(err)
	}
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(10 * time.Millisecond) {
		found, err := jobs.List(ctx)
		if err != nil || len(found) != 1 || !found[0].Running {
			t.Fatalf("found %+v, err = %v", found, err)
		}
		if found[0].TookJob {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("it took a job, and that is not said")
		}
	}
	cancel()
	if err := jobs.AwaitEnd(ctx, "rnr_1"); !errors.Is(err, context.Canceled) {
		t.Fatalf("err = %v: its end is waited for after the agent's", err)
	}
	ended := make(chan error, 1)
	go func() { ended <- jobs.AwaitEnd(context.Background(), "rnr_1") }()
	select {
	case err := <-ended:
		t.Fatalf("err = %v: it runs", err)
	case <-time.After(100 * time.Millisecond):
	}
	if err := os.WriteFile(filepath.Join(f.driver.HomeRoot, "symphony-gh-web-1", "go"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := <-ended; err != nil {
		t.Fatal(err)
	}
	if found, _ := jobs.List(context.Background()); len(found) != 1 || found[0].Running || found[0].Status != 0 || !found[0].TookJob {
		t.Fatalf("found %+v", found)
	}
	if jobs.AwaitEnd(context.Background(), "rnr_2") == nil {
		t.Fatal("no such runner, and no error")
	}
}

func TestAJobTheVMsRestartEndedBroke(t *testing.T) {
	jobs, _ := newGitHubJobs(t, "exit 0")
	if found, err := jobs.List(context.Background()); err != nil || len(found) != 0 {
		t.Fatalf("found %+v, err = %v", found, err)
	}
	folder := jobs.folder("rnr_1")
	if err := os.MkdirAll(folder, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(folder, githubRecord), []byte(`{"account":"symphony-gh-web-1","place":1}`), 0o600); err != nil {
		t.Fatal(err)
	}
	// Its lock was taken: its job ran, and nothing said how it ended.
	if err := os.WriteFile(filepath.Join(folder, githubLock), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if runner := ended(t, jobs, "rnr_1"); runner.Status == 0 || runner.Why != "The VM started again in the middle of it." {
		t.Fatalf("ended %+v", runner)
	}
	if err := jobs.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
}

// A cleaner that a signal ended says who did: the agent that stops, or something else.
func TestAWorkFolderThatCouldNotBeEmptiedSaysWhy(t *testing.T) {
	for script, want := range map[string]string{
		"kill -KILL $$":                     "emptying the work folder of symphony-gh-web-1: something other than this removal ended it: signal: killed",
		"echo no; exit 3":                   "emptying the work folder of symphony-gh-web-1: exit status 3: no",
		"touch \"$0.begun\"; exec sleep 30": "emptying the work folder of symphony-gh-web-1: cut short, as the agent stops: signal: killed",
	} {
		jobs, f := newGitHubJobs(t, "exit 0")
		if err := jobs.Start(context.Background(), githubrunner.Start{ID: "rnr_1", Repository: "web", Configuration: "secret"}); err != nil {
			t.Fatal(err)
		}
		ended(t, jobs, "rnr_1")
		if err := os.WriteFile(f.driver.Tools.Launchctl, []byte("#!/bin/sh\ncase \"$1\" in asuser) "+script+" ;; esac\n"), 0o755); err != nil {
			t.Fatal(err)
		}
		// The agent stops once the cleaner that does not end has begun.
		ctx, cancel := context.WithCancel(context.Background())
		go func() {
			for ctx.Err() == nil {
				if _, err := os.Stat(f.driver.Tools.Launchctl + ".begun"); err == nil {
					cancel()
				}
				time.Sleep(10 * time.Millisecond)
			}
		}()
		err := jobs.Remove(ctx, "rnr_1")
		cancel()
		if err == nil || !strings.HasPrefix(err.Error(), want) {
			t.Errorf("%s: %v", script, err)
		}
		if _, err := os.Stat(jobs.folder("rnr_1")); err != nil {
			t.Errorf("%s: the runner is forgotten, so nothing removes it again: %v", script, err)
		}
	}
}

func TestAStartCutShortBeforeItsJobRanSaysSo(t *testing.T) {
	jobs, _ := newGitHubJobs(t, "exit 0")
	folder := jobs.folder("rnr_1")
	if err := os.MkdirAll(folder, 0o700); err != nil {
		t.Fatal(err)
	}
	// The record is written; the agent stopped before the job's lock was taken.
	if err := os.WriteFile(filepath.Join(folder, githubRecord), []byte(`{"account":"symphony-gh-web-1","place":1}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if runner := ended(t, jobs, "rnr_1"); runner.Status == 0 || runner.Why != "Its start was cut short before its job ran." {
		t.Fatalf("ended %+v", runner)
	}
}

func TestNoOtherAccountsProcessesAreEnded(t *testing.T) {
	jobs, f := newGitHubJobs(t, "exit 0")
	for _, user := range []account{{name: "admin", uid: "503"}, {name: "symphony-run-x", uid: "501"}, {name: githubPrefix + "web-1", uid: "0"}} {
		if jobs.killProcesses(context.Background(), user) == nil {
			t.Errorf("ended %+v", user)
		}
	}
	if strings.Contains(strings.Join(f.argv(t), "\n"), "pkill") {
		t.Fatal("pkill ran")
	}
}

func TestAHostWithoutXcodeOrThatIsNoVMRunsNoJobs(t *testing.T) {
	jobs, f := newGitHubJobs(t, "exit 0")
	if err := jobs.Ready(context.Background()); err != nil {
		t.Fatal(err)
	}
	jobs.Driver.Tools.Xcodebuild = "/nowhere/xcodebuild"
	if jobs.Ready(context.Background()) == nil {
		t.Fatal("ready")
	}
	jobs.Driver.Tools.Xcodebuild = f.driver.Tools.ID
	f.write(t, "not-vm", "")
	if err := jobs.Ready(context.Background()); err == nil || !strings.Contains(err.Error(), "VM only") {
		t.Fatalf("err = %v", err)
	}
}

func TestTheProgramIsGitHubsOwnAndChecked(t *testing.T) {
	jobs, _ := newGitHubJobs(t, "exit 0")
	if err := os.RemoveAll(jobs.Programs.Root); err != nil {
		t.Fatal(err)
	}
	jobs.Download = func(_ context.Context, version, _ string, out io.Writer) error {
		var packed bytes.Buffer
		zipped := gzip.NewWriter(&packed)
		writer := tar.NewWriter(zipped)
		_ = writer.WriteHeader(&tar.Header{Name: "run.sh", Mode: 0o755})
		_ = writer.Close()
		_ = zipped.Close()
		_, err := out.Write(packed.Bytes())
		return err
	}
	if err := jobs.Prepare(context.Background()); err == nil || !strings.Contains(err.Error(), "SHA-256") {
		t.Fatalf("err = %v", err)
	}
}

func TestTheMemoryOfAJobIsWhatItsAccountsProcessesUse(t *testing.T) {
	jobs, f := newGitHubJobs(t, `while [ ! -f "$HOME/go" ]; do sleep 0.02; done`)
	f.driver.Tools.Top = filepath.Join(filepath.Dir(f.driver.Tools.ID), "top")
	printed := "Processes: 738 total\\nPID    UID MEM\\n10 501 5216K\\n11 501 44M+\\n12 501 2G-\\n13 501 100B\\n14 502 8G\\n15 501 N/A\\n16 501 +\\n"
	if err := os.WriteFile(f.driver.Tools.Top, []byte("#!/bin/sh\nprintf '"+printed+"'\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	if err := jobs.Start(ctx, githubrunner.Start{ID: "rnr_1", Repository: "web", Configuration: "x"}); err != nil {
		t.Fatal(err)
	}
	if used, err := jobs.UsedMB(ctx); err != nil || len(used) != 1 || used["rnr_1"] != 2048+44+5 {
		t.Fatalf("used %v, err = %v", used, err)
	}
	// What this Mac's own top prints reads.
	printedHere, err := exec.Command("/usr/bin/top", "-l", "1", "-stats", "pid,uid,mem").Output()
	if err != nil || readUsedKB(string(printedHere))["0"] == 0 {
		t.Fatalf("root uses %v, err = %v", readUsedKB(string(printedHere)), err)
	}
	if err := os.WriteFile(filepath.Join(f.driver.HomeRoot, "symphony-gh-web-1", "go"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	ended(t, jobs, "rnr_1")
}

// pf forgets its rules when the VM starts. The agent's start loads the fence again once the VM has an account of GitHub jobs,
// so what a step left for the desktop user's next login is fenced before any job starts; a VM with none loads nothing.
func TestTheAgentsStartLoadsTheFenceWhenTheVMHasAnAccountOfGitHubJobs(t *testing.T) {
	jobs, f := newGitHubJobs(t, "echo ran")
	ctx := context.Background()
	if err := jobs.FenceAtStart(ctx); err != nil {
		t.Fatal(err)
	}
	if argv := strings.Join(f.argv(t), "\n"); strings.Contains(argv, "pfctl") {
		t.Fatalf("a fence loaded with no account\n%s", argv)
	}
	if err := jobs.Start(ctx, githubrunner.Start{ID: "rnr_1", Repository: "web", Configuration: "x"}); err != nil {
		t.Fatal(err)
	}
	ended(t, jobs, "rnr_1")
	if err := os.Remove(filepath.Join(f.state, "rules")); err != nil {
		t.Fatal(err)
	}
	f.resetArgv()
	restarted := &GitHubJobs{Driver: f.driver, Root: jobs.Root, Programs: jobs.Programs, Log: jobs.Log}
	if err := restarted.FenceAtStart(ctx); err != nil {
		t.Fatal(err)
	}
	if rules, _ := os.ReadFile(filepath.Join(f.state, "rules")); !strings.Contains(string(rules), "user { 501") {
		t.Fatalf("rules\n%s", rules)
	}
}

// Nothing fences this test's own user, so the check, which makes real connections, has to say so.
func TestTheFenceIsCheckedWithRealConnectionsBeforeAJob(t *testing.T) {
	waysInNothingServes(t)
	jobs, f := newGitHubJobs(t, "echo ran")
	jobs.CheckFence = checkFence
	err := jobs.Start(context.Background(), githubrunner.Start{ID: "rnr_1", Repository: "web", Configuration: "x"})
	if err == nil || !strings.Contains(err.Error(), "a job reaches the agent's ports") {
		t.Fatalf("err = %v", err)
	}
	if output := readFrom(filepath.Join(jobs.folder("rnr_1"), githubLog), 0); output != "" {
		t.Fatalf("the job ran: %s", output)
	}
	for status, want := range map[string]string{"0": "", "3": "does not reach a server of its own", "5": "reaches the VM's private network", "6": "a way into the VM", "9": "could not be checked"} {
		if err := os.WriteFile(f.driver.Tools.Launchctl, []byte("#!/bin/sh\nexit "+status+"\n"), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := checkFence(context.Background(), jobs, account{name: "symphony-gh-web-1", uid: "501", gid: "501"}); (err == nil) != (want == "") || err != nil && !strings.Contains(err.Error(), want) {
			t.Fatalf("status %s: err = %v", status, err)
		}
	}
}

// The check has a port of the agent's to try and a private address of the VM's, or says why not.
func TestTheFenceCheckNeedsAPortOfTheAgentsAndAPrivateAddress(t *testing.T) {
	taken, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer taken.Close()
	port := taken.Addr().(*net.TCPAddr).Port
	jobs, _ := newGitHubJobs(t, "echo ran")
	jobs.Driver.ProxyPorts = PortRange{First: port, Last: port}
	if err := checkFence(context.Background(), jobs, account{name: "symphony-gh-web-1", uid: "501", gid: "501"}); err == nil || !strings.Contains(err.Error(), "no free port of the agent's") {
		t.Fatalf("err = %v", err)
	}

	defer func(addresses func() ([]net.Addr, error)) { interfaceAddresses = addresses }(interfaceAddresses)
	loopbackOnly := []net.Addr{&net.IPNet{IP: net.IPv4(127, 0, 0, 1), Mask: net.CIDRMask(8, 32)}, &net.IPNet{IP: net.ParseIP("fd00::1"), Mask: net.CIDRMask(64, 128)}}
	interfaceAddresses = func() ([]net.Addr, error) { return loopbackOnly, nil }
	if _, err := privateAddress(); err == nil || !strings.Contains(err.Error(), "no private address") {
		t.Fatalf("err = %v", err)
	}
	interfaceAddresses = func() ([]net.Addr, error) { return nil, errors.New("no interfaces") }
	if _, err := privateAddress(); err == nil {
		t.Fatal("no error")
	}
	interfaceAddresses = func() ([]net.Addr, error) {
		return append(loopbackOnly, &net.IPNet{IP: net.IPv4(192, 168, 64, 3), Mask: net.CIDRMask(24, 32)}), nil
	}
	if address, err := privateAddress(); address != "192.168.64.3" || err != nil {
		t.Fatalf("address %q, err = %v", address, err)
	}
}

// pf reads the rules as they are written; -n loads nothing and needs no root. The desktop user is fenced in with the jobs
// during a step.
func TestPfReadsTheFence(t *testing.T) {
	rules := fenceRules([]string{"501", "502"}, "503", DefaultProxyPorts, PortRange{First: 22, Last: 22})
	want := "block return out quick proto { tcp udp } from any to { 127.0.0.0/8 ::1 } port 22:22 user { 501 502 503 }\n"
	if !strings.Contains(rules, want) || strings.Contains(rules, "tag") || strings.Count(rules, "user { 501 502 503 }") != 4 {
		t.Fatalf("rules\n%s", rules)
	}
	if outside := fenceRules([]string{"501"}, "", DefaultProxyPorts); !strings.Contains(outside, "port 47200:47455 user { 501 }") {
		t.Fatalf("rules\n%s", outside)
	}
	command := exec.Command("/sbin/pfctl", "-n", "-f", "-")
	command.Stdin = strings.NewReader(rules)
	if said, err := command.CombinedOutput(); err != nil && !strings.Contains(string(said), "Permission denied") {
		t.Fatalf("%v: %s\n%s", err, said, rules)
	}
}

// A port the fence closes drops the connection on macOS: nc then waits for TCP's own 75 s unless told otherwise (-G; -w
// does not bound a connect). Every try has a connect time, or the check outlives its own limit (trial 3.4, 2026-12-18).
func TestEveryTryOfTheFenceCheckHasAConnectTime(t *testing.T) {
	tries := 0
	for _, line := range strings.Split(fenceScript, "\n") {
		if strings.Contains(line, "/usr/bin/nc -z") {
			tries++
			if !strings.Contains(line, "-G 2") {
				t.Fatalf("no connect time: %s", line)
			}
		}
	}
	if tries != 5 {
		t.Fatalf("%d tries", tries)
	}
}

// A check ended by its limit says how long it ran and where it was, from what it printed last.
func TestAFenceCheckThatHangsSaysWhereAndHowLong(t *testing.T) {
	waysInNothingServes(t)
	jobs, f := newGitHubJobs(t, "echo ran")
	defer func(within time.Duration) { fenceCheckWithin = within }(fenceCheckWithin)
	fenceCheckWithin = 3 * time.Second
	if err := os.WriteFile(f.driver.Tools.Launchctl, []byte("#!/bin/sh\necho 'its own server 48700: reached'\necho \"the agent's port 47201\"\nexec sleep 30\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	err := checkFence(context.Background(), jobs, account{name: "symphony-gh-web-1", uid: "501", gid: "501"})
	if err == nil || !strings.Contains(err.Error(), "it could not be checked: ended after ") || !strings.Contains(err.Error(), "while trying the agent's port 47201") {
		t.Fatalf("err = %v", err)
	}
	if err := os.WriteFile(f.driver.Tools.Launchctl, []byte("#!/bin/sh\nexec sleep 30\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	fenceCheckWithin = 300 * time.Millisecond
	if err := checkFence(context.Background(), jobs, account{name: "symphony-gh-web-1", uid: "501", gid: "501"}); err == nil || !strings.Contains(err.Error(), "before it printed anything") {
		t.Fatalf("err = %v", err)
	}
}

// The check tries the agent's port on ::1 too, and the agent's status page and the VM's ways in on the loopback, together.
func TestTheFenceCheckTriesIPv6AndTheVMsOwnPorts(t *testing.T) {
	listen := func(network, address string) string {
		listener, err := net.Listen(network, address)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { listener.Close() })
		return listeningPort(listener)
	}
	own, private := strconv.Itoa(freePortOrFail(t)), closedPort(t)
	run := func(args ...string) (int, string) {
		command := exec.Command("/bin/sh", append([]string{"-c", fenceScript, "job"}, args...)...)
		said, err := command.CombinedOutput()
		var exit *exec.ExitError
		if errors.As(err, &exit) {
			return exit.ExitCode(), string(said)
		}
		if err != nil {
			t.Fatalf("%v: %s", err, said)
		}
		return 0, string(said)
	}
	// What answers each datagram on UDP, as the agent's own servers do for the check.
	echo := func(network, address string) string {
		conn, err := echoUDP(network, address)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { conn.Close() })
		_, port, _ := net.SplitHostPort(conn.LocalAddr().String())
		return port
	}
	udpOwn, udpClosed := echo("udp4", "127.0.0.1:0"), closedPort(t)
	onlyIPv6 := listen("tcp6", "[::1]:0")
	if status, _ := run(own, onlyIPv6, "127.0.0.1", private, udpOwn, udpClosed); status != 4 {
		t.Fatalf("the agent's port on ::1: status %d", status)
	}
	wayIn := listen("tcp4", "127.0.0.1:0")
	// The port reached is named.
	if status, said := run(own, closedPort(t), "127.0.0.1", private, udpOwn, udpClosed, closedPort(t), wayIn, closedPort(t)); status != 6 || !strings.Contains(said, "reached "+wayIn) {
		t.Fatalf("a way in: status %d, said %q", status, said)
	}
	if status, said := run(own, closedPort(t), "127.0.0.1", private, udpOwn, udpClosed, closedPort(t)); status != 0 {
		t.Fatalf("nothing reached: status %d, said %q", status, said)
	}
	// Over UDP: an answer is reached, none is refused; with no answer from its own server, nothing would be told.
	if status, said := run(own, closedPort(t), "127.0.0.1", private, udpClosed, udpClosed); status != 3 || !strings.Contains(said, "its own UDP server "+udpClosed) {
		t.Fatalf("its own UDP server unanswered: status %d, said %q", status, said)
	}
	agentPort := closedPort(t)
	echo("udp4", "127.0.0.1:"+agentPort)
	if status, said := run(own, agentPort, "127.0.0.1", private, udpOwn, udpClosed); status != 4 || !strings.Contains(said, "the agent's UDP port "+agentPort) {
		t.Fatalf("the agent's UDP port: status %d, said %q", status, said)
	}
	agentIPv6Port := closedPort(t)
	echo("udp6", "[::1]:"+agentIPv6Port)
	if status, said := run(own, agentIPv6Port, "127.0.0.1", private, udpOwn, udpClosed); status != 4 || !strings.Contains(said, "the agent's UDP port "+agentIPv6Port+" on ::1") {
		t.Fatalf("the agent's UDP port on ::1: status %d, said %q", status, said)
	}
	privateUDP := echo("udp4", "127.0.0.1:0")
	if status, said := run(own, closedPort(t), "127.0.0.1", private, udpOwn, privateUDP); status != 5 || !strings.Contains(said, "over UDP "+privateUDP) {
		t.Fatalf("the private address over UDP: status %d, said %q", status, said)
	}
}

// A port of the VM's that nothing serves would refuse a job's try whether the fence holds or not: the agent listens on it
// for the check, so the check proves the fence there too. One served already is left to its server.
func TestTheFenceCheckListensOnTheVMsPortsNothingServes(t *testing.T) {
	served, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer served.Close()
	unserved := freePortOrFail(t)
	held, err := listenOnUnservedPorts([]int{unserved, served.Addr().(*net.TCPAddr).Port})
	if err != nil {
		t.Fatal(err)
	}
	defer closeAll(held)
	if len(held) != 1 || held[0].Addr().(*net.TCPAddr).Port != unserved {
		t.Fatalf("held %v", held)
	}
}

// The check itself listens on the VM's ports nothing serves while the job's account tries them: each one is reached, by a
// stand-in for the account that tries every port the check names after the private address's.
func TestTheFenceCheckHasTheVMsUnservedPortsListenedOnWhileItRuns(t *testing.T) {
	waysInNothingServes(t)
	jobs, f := newGitHubJobs(t, "echo ran")
	tryEach := `while [ "$1" != job ]; do shift; done; shift 7
for port; do /usr/bin/nc -z -G 1 -w 1 127.0.0.1 "$port" > /dev/null 2>&1 || { echo "nothing listens on $port"; exit 9; }; done`
	if err := os.WriteFile(f.driver.Tools.Launchctl, []byte("#!/bin/sh\n"+tryEach+"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := checkFence(context.Background(), jobs, account{name: "symphony-gh-web-1", uid: "501", gid: "501"}); err != nil {
		t.Fatal(err)
	}
}

// waysInNothingServes has the check try the VM's ways in on ports of the test's own, which nothing serves.
func waysInNothingServes(t *testing.T) {
	t.Helper()
	before := macWaysIn
	macWaysIn = []int{freePortOrFail(t), freePortOrFail(t)}
	t.Cleanup(func() { macWaysIn = before })
}

// closedPort is a loopback port nothing listens on.
func closedPort(t *testing.T) string {
	t.Helper()
	return strconv.Itoa(freePortOrFail(t))
}

func freePortOrFail(t *testing.T) int {
	t.Helper()
	port, err := freePort()
	if err != nil {
		t.Fatal(err)
	}
	return port
}

// The job script, run as it is: a link the job makes is one the desktop user can read, as a step at the desktop follows
// links to the tools the job installed (mise's installs/erlang/28 -> 28.5). A link takes no inherited rights, only its mode.
func TestALinkAJobMakesIsReadableByTheDesktopUser(t *testing.T) {
	root, _ := filepath.EvalSymlinks(t.TempDir())
	home, program := filepath.Join(root, "home"), filepath.Join(root, "program")
	_ = os.MkdirAll(home, 0o700)
	_ = os.MkdirAll(program, 0o755)
	if err := os.WriteFile(filepath.Join(program, "run.sh"), []byte("#!/bin/sh\nln -s 28.5 28\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	command := exec.Command("/bin/sh", "-c", "umask 077 && /bin/sh -c \"$0\" job \"$1\"", jobScript, program)
	command.Env = []string{"HOME=" + home, "PATH=/usr/bin:/bin"}
	if output, err := command.CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, output)
	}
	link, err := os.Lstat(filepath.Join(home, "runner", "28"))
	if err != nil {
		t.Fatal(err)
	}
	if link.Mode().Perm()&0o004 == 0 {
		t.Fatalf("the link's mode is %v", link.Mode())
	}
}
