//go:build darwin

package macuser

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// The processes of a jobs' account, and of a ticket's sandbox user at its next start and at its removal, are ended whatever
// they do meanwhile: a child forked while they are killed, and a job of the account's launchd that starts its program again
// each time it is ended. One that will not end fails it, named, and the user stays.
func TestEveryProcessOfAnAccountIsEndedEvenOneForkedDuringTheKill(t *testing.T) {
	jobs, f := newGitHubJobs(t, "exit 0")
	if _, err := f.driver.Create(context.Background(), spec(t)); err != nil {
		t.Fatal(err)
	}
	box := sandbox.Sandbox{Key: ticket}
	bin := filepath.Dir(f.driver.Tools.ID)
	running := filepath.Join(f.state, "ps")
	// pkill -KILL ends what ps lists; the first time, a child was forked meanwhile. Without the account's domains booted out,
	// launchd starts a program again under a new pid each time.
	pkill := `#!/bin/sh
echo "pkill $*" >> ` + f.state + `/argv
[ "$1" = -KILL ] || exit 0
[ -f ` + f.state + `/stubborn ] && exit 0
if [ ! -f ` + f.state + `/forked ]; then touch ` + f.state + `/forked; echo "101 S /bin/sh -c child" > ` + running + `
elif [ -f ` + f.state + `/kept-alive ] && [ ! -f ` + f.state + `/booted-out ]; then echo "$(( $(cut -d' ' -f1 ` + running + `) + 1 )) S /bin/sh -c again" > ` + running + `
else : > ` + running + `; fi
exit 0
`
	launchctl := "#!/bin/sh\necho \"launchctl $*\" >> " + f.state + "/argv\n[ \"$*\" = 'bootout user/501' ] && touch " + f.state + "/booted-out\nexit 0\n"
	for name, body := range map[string]string{"pkill": pkill, "launchctl": launchctl} {
		if err := os.WriteFile(filepath.Join(bin, name), []byte(body), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	mark := func(name string, there bool) {
		t.Helper()
		_ = os.Remove(filepath.Join(f.state, name))
		if there {
			if err := os.WriteFile(filepath.Join(f.state, name), nil, 0o644); err != nil {
				t.Fatal(err)
			}
		}
	}
	defer func(within time.Duration) { killedWithin = within }(killedWithin)
	for _, ended := range []struct {
		name string
		end  func() error
	}{
		{"a jobs' account", func() error {
			return jobs.killProcesses(context.Background(), account{name: githubPrefix + "web-1", uid: "501", gid: "501"})
		}},
		{"a ticket's user", func() error {
			return f.driver.stopUserProcesses(context.Background(), ticket, account{name: userName(ticket), uid: "501", gid: "501"})
		}},
		// Last: it removes the user.
		{"a ticket's removal", func() error { return f.driver.Remove(context.Background(), box) }},
	} {
		start := func(kept, stubborn bool) error {
			t.Helper()
			mark("forked", false)
			mark("booted-out", false)
			mark("kept-alive", kept)
			mark("stubborn", stubborn)
			f.resetArgv()
			if err := os.WriteFile(running, []byte("100 S /bin/sh job\n"), 0o644); err != nil {
				t.Fatal(err)
			}
			return ended.end()
		}
		killedWithin = 300 * time.Millisecond
		if err := start(false, true); err == nil || !strings.Contains(err.Error(), "pid 100 (/bin/sh job)") {
			t.Fatalf("%s: err = %v", ended.name, err)
		}
		if count(f.argv(t), "sysadminctl -deleteUser") != 0 {
			t.Fatalf("%s: the user was deleted while a process of it runs", ended.name)
		}
		killedWithin = 5 * time.Second
		for _, kept := range []bool{true, false} {
			if _, found, _ := f.driver.lookup(context.Background(), userName(ticket)); !found {
				break
			}
			if err := start(kept, false); err != nil {
				t.Fatalf("%s, kept alive %v: %v", ended.name, kept, err)
			}
			if left, _ := os.ReadFile(running); len(left) != 0 {
				t.Fatalf("%s, kept alive %v: still running %s", ended.name, kept, left)
			}
			argv := f.argv(t)
			bootout, stop := lineFrom(argv, "launchctl bootout user/501", 0), lineFrom(argv, "pkill -STOP -U 501", 0)
			if bootout < 0 || stop < bootout || lineFrom(argv, "pkill -KILL -U 501", 0) != stop+1 {
				t.Fatalf("%s, kept alive %v:\n%s", ended.name, kept, strings.Join(argv, "\n"))
			}
		}
	}
}

// Real processes, in a group of their own that stands in for the user: one that ignores TERM, and one that forks itself
// again and again, each time under a new pid.
func TestARealProcessThatIgnoresTERMOrForksIsEnded(t *testing.T) {
	for name, program := range map[string]string{
		"ignores TERM": "trap '' TERM HUP INT\nwhile :; do sleep 0.05; done\n",
		"forks":        "sleep 0.01\n\"$0\" &\n",
	} {
		t.Run(name, func(t *testing.T) {
			f := newFixture(t)
			script := filepath.Join(f.state, "program")
			if err := os.WriteFile(script, []byte("#!/bin/sh\n"+program), 0o755); err != nil {
				t.Fatal(err)
			}
			command := exec.Command(script)
			command.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
			if err := command.Start(); err != nil {
				t.Fatal(err)
			}
			group := strconv.Itoa(command.Process.Pid)
			t.Cleanup(func() { _ = syscall.Kill(-command.Process.Pid, syscall.SIGKILL) })
			go func() { _ = command.Wait() }()
			time.Sleep(100 * time.Millisecond)

			// As the system's: ps lists the group, and pkill signals one pid after another, from a list it read before.
			f.driver.Tools.Ps = filepath.Join(f.state, "group-ps")
			f.driver.Tools.Pkill = filepath.Join(f.state, "group-pkill")
			for path, body := range map[string]string{
				f.driver.Tools.Ps:    "exec /bin/ps -ww -g " + group + " -o pid=,stat=,command=\n",
				f.driver.Tools.Pkill: "for pid in $(/bin/ps -g " + group + " -o pid=); do kill \"$1\" $pid 2> /dev/null; done\nexit 0\n",
			} {
				if err := os.WriteFile(path, []byte("#!/bin/sh\n"+body), 0o755); err != nil {
					t.Fatal(err)
				}
			}
			user := account{name: userName(ticket), uid: "501", gid: "501"}
			if running, err := f.driver.userProcesses(context.Background(), user, ""); err != nil || len(running) == 0 {
				t.Fatalf("nothing runs: %v", err)
			}
			if err := f.driver.stopUserProcesses(context.Background(), ticket, user); err != nil {
				t.Fatal(err)
			}
			time.Sleep(50 * time.Millisecond)
			if running, err := f.driver.userProcesses(context.Background(), user, ""); err != nil || len(running) != 0 {
				t.Fatalf("still running %v, %v", running, err)
			}
		})
	}
}
