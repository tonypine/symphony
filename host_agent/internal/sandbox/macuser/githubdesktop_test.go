//go:build darwin

package macuser

import (
	"context"
	"errors"
	"io"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/desktop"
	"github.com/tonypine/symphony/host_agent/internal/desktopstep"
	"github.com/tonypine/symphony/host_agent/internal/githubrunner"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// The test's own program is the agent's too: what symphony-desktop-step runs in a job.
func init() {
	if len(os.Args) > 1 && os.Args[1] == desktopstep.Subcommand {
		os.Exit(desktopstep.Run(os.Args[2:], os.Stdout, os.Stderr))
	}
}

// A job's step at the desktop: in the job's turn, as the desktop's user, with the variables it named and the job's home open only
// while it runs. A shell it leaves running, a system program, is ended at its end, and the desktop user stays fenced in with
// the jobs.
func TestAJobsDesktopStepRunsInItsTurnWithOnlyWhatItNamed(t *testing.T) {
	// Spelt by the step's shell alone: the commands that start it carry no mark.
	mark := "left-by-" + strconv.Itoa(os.Getpid())
	jobs, f := newGitHubJobs(t, `export SIGNING_PASSWORD=secret NAMED=shown
cd "$HOME/runner"
symphony-desktop-step --env NAMED --limit 1 -- sh -c 'env | sort; cat > made < /dev/null; touch "`+"$0"+`"
nohup /bin/sh -c "while :; do sleep 0.2; done" "left-by-$(echo `+strconv.Itoa(os.Getpid())+`)" > /dev/null 2>&1 < /dev/null & echo $! > "`+"$0"+`.leftover"; exit 7' "$HOME/ran"
echo "the step ended with $?"
cd / && symphony-desktop-step -- true
echo "outside its home it ended with $?"`)
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	f.driver.AsUser = []string{self, "as-user"}
	ctx := context.Background()
	// The desktop user's processes are this test's that carry its mark, the shell the step leaves.
	f.driver.DesktopProcesses = func(ctx context.Context) ([]desktop.Process, error) {
		out, err := exec.CommandContext(ctx, "/bin/ps", "-U", strconv.Itoa(os.Getuid()), "-ww", "-o", "pid=,command=").Output()
		if err != nil {
			return nil, err
		}
		var marked []desktop.Process
		for _, line := range strings.Split(string(out), "\n") {
			fields := strings.Fields(line)
			if len(fields) < 2 || !strings.Contains(line, mark) {
				continue
			}
			pid, _ := strconv.Atoi(fields[0])
			if path, err := desktop.ExecutablePath(pid); err == nil {
				marked = append(marked, desktop.Process{PID: pid, Path: path})
			}
		}
		return marked, nil
	}

	// A QA pass has the desktop: the job waits behind it.
	lock := f.driver.Desktop.Lock
	release, err := lock.Take(ctx, manifest.DesktopTurn{Kind: manifest.DesktopTurnQA, Sandbox: "sy-1"})
	if err != nil {
		t.Fatal(err)
	}
	if err := jobs.Start(ctx, githubrunner.Start{ID: "rnr_1", Repository: "web", Configuration: "x"}); err != nil {
		t.Fatal(err)
	}
	home := filepath.Join(f.driver.HomeRoot, "symphony-gh-web-1")
	await(t, "the job's turn in the line", func() bool {
		waiting := f.driver.DesktopTurns().Waiting
		return len(waiting) == 1 && waiting[0].RunnerID == "rnr_1"
	})
	if _, err := os.Stat(filepath.Join(home, "ran")); err == nil || contains(f.argv(t), "chmod +a "+f.driver.desktopOpen()+" "+home) {
		t.Fatal("the step ran, or the home was open, before its turn")
	}
	release()

	output := ended(t, jobs, "rnr_1").Output
	for _, want := range []string{"NAMED=shown\n", "USER=symphony-desktop\n", "HOME=" + home + "/.tmp/desktop-home\n", "TMPDIR=" + home + "/.tmp/desktop", "the step ended with 7\n",
		"outside the job's home", "outside its home it ended with 1\n"} {
		if !strings.Contains(output, want) {
			t.Fatalf("no %q in\n%s", want, output)
		}
	}
	if strings.Contains(output, "SIGNING_PASSWORD") || strings.Contains(output, desktopstep.SocketVariable+"=") {
		t.Fatalf("a variable the step did not name\n%s", output)
	}
	argv := f.argv(t)
	if count(argv, "chmod +a "+f.driver.desktopOpen()+" "+home) != 1 || count(argv, "chmod -a "+f.driver.desktopOpen()+" "+home) != 1 {
		t.Fatalf("the home was not opened and closed once\n%s", strings.Join(argv, "\n"))
	}
	// The shell the step left, /bin/sh, is gone.
	text, err := os.ReadFile(filepath.Join(home, "ran.leftover"))
	if err != nil {
		t.Fatal(err)
	}
	leftover, _ := strconv.Atoi(strings.TrimSpace(string(text)))
	t.Cleanup(func() { _ = syscall.Kill(leftover, syscall.SIGKILL) })
	if leftover == 0 || !errors.Is(syscall.Kill(leftover, 0), syscall.ESRCH) {
		t.Fatalf("the shell the step left, pid %d, still runs", leftover)
	}
	// Loaded at the job's start and again at the step's; the desktop user is in it for good, with the job.
	if loads := count(argv, "pfctl -a "+githubPfAnchor+" -f -"); loads != 2 {
		t.Fatalf("the fence was loaded %d times", loads)
	}
	if rules, _ := os.ReadFile(filepath.Join(f.state, "rules")); !strings.Contains(string(rules), "user { 501 502 }") {
		t.Fatalf("the desktop user is not in the job's fence\n%s", rules)
	}
	if f.driver.DesktopTurns().Holder != nil {
		t.Fatal("the desktop is still held")
	}
	if err := jobs.Remove(ctx, "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(f.driver.control("rnr_1")); !os.IsNotExist(err) {
		t.Fatal("its socket is left")
	}
}

func TestAJobReachesTheDesktopOfAnAgentThatStartedAgainAndItsCancelEndsTheCommand(t *testing.T) {
	jobs, f := newGitHubJobs(t, `while [ ! -f "$HOME/go" ]; do sleep 0.02; done
symphony-desktop-step -- sh -c 'echo $$ > pid; sleep 60' & step=$!
while [ ! -s pid ]; do sleep 0.02; done
kill $step; wait $step; echo cancelled`)
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	f.driver.AsUser = []string{self, "as-user"}
	ctx := context.Background()
	if err := jobs.Start(ctx, githubrunner.Start{ID: "rnr_1", Repository: "web", Configuration: "x"}); err != nil {
		t.Fatal(err)
	}
	// The agent goes, its socket with it, and another comes.
	jobs.desktops["rnr_1"].Close()
	after := &GitHubJobs{Driver: f.driver, Root: jobs.Root, Programs: jobs.Programs, Log: log.New(io.Discard, "", 0)}
	after.ServeDesktops(ctx)
	home := filepath.Join(f.driver.HomeRoot, "symphony-gh-web-1")
	if err := os.WriteFile(filepath.Join(home, "go"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if output := ended(t, after, "rnr_1").Output; !strings.Contains(output, "cancelled") {
		t.Fatalf("output %s", output)
	}
	await(t, "the desktop's release", func() bool { return f.driver.DesktopTurns().Holder == nil })
}

func TestAStepIsRefusedWhileSomeoneElseIsAtTheDesktop(t *testing.T) {
	jobs, f := newGitHubJobs(t, `symphony-desktop-step -- true; echo "ended with $?"`)
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	f.driver.AsUser = []string{self, "as-user"}
	if err := os.WriteFile(filepath.Join(f.state, "console"), []byte("admin\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := jobs.Start(context.Background(), githubrunner.Start{ID: "rnr_1", Repository: "web", Configuration: "x"}); err != nil {
		t.Fatal(err)
	}
	if output := ended(t, jobs, "rnr_1").Output; !strings.Contains(output, "symphony-desktop is not logged in at the desktop") || !strings.Contains(output, "ended with 1") {
		t.Fatalf("output %s", output)
	}
}

// A step's folder is checked when the step asks, and entered only by the step's own user when it starts: a job that swaps a
// folder on the checked path for a link into another job's home meanwhile does not have the step start there. The agent
// starts the command in "/", never in the folder (root would follow the link), and the user's own entry fails where the
// user may not go (here a folder no one may enter, as another job's closed home is to the desktop user).
func TestAStepsFolderSwappedForALinkAfterItsCheckIsNotEntered(t *testing.T) {
	jobs, f := newGitHubJobs(t, "exit 0")
	ctx := context.Background()
	user := account{name: "symphony-gh-web-1", uid: "501", gid: "501"}
	home := resolve(jobs.home(user.name))
	checked := filepath.Join(home, "runner", "work", "repo")
	other := filepath.Join(f.state, "other-home")
	for _, folder := range []string{checked, filepath.Join(other, "repo")} {
		if err := os.MkdirAll(folder, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	job, err := jobs.stepJob(ctx, user, desktopstep.Request{Argv: []string{"/bin/pwd"}, Dir: checked})
	if err != nil {
		t.Fatal(err)
	}
	if job.Dir != "/" || !strings.Contains(strings.Join(job.Argv, " "), " --dir "+checked+" -- ") {
		t.Fatalf("dir %q, argv %v", job.Dir, job.Argv)
	}
	// After the check: the job's work folder becomes a link to the other home, closed to the step's user.
	if err := os.RemoveAll(filepath.Join(home, "runner", "work")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(other, filepath.Join(home, "runner", "work")); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(other, 0o000); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(other, 0o755) })
	command := exec.Command(job.Argv[0], job.Argv[1:]...)
	command.Dir, command.Env = job.Dir, job.Env
	output, err := command.CombinedOutput()
	if err == nil || strings.Contains(string(output), other) {
		t.Fatalf("the step started in the other home: %q, %v", output, err)
	}
}
