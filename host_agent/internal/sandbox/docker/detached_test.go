//go:build !windows

package docker

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

// sleeper starts a process in a session of its own that runs until it is killed, and answers its pid.
func sleeper(t *testing.T, environment ...string) *exec.Cmd {
	t.Helper()
	command := exec.Command("sleep", "60")
	command.Env = append([]string{"PATH=" + os.Getenv("PATH")}, environment...)
	command.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := command.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = command.Process.Kill() })
	return command
}

// A browser the adapter started detached, in a session of its own, is ended with its session by the mark its
// environment carries, as are the processes it started that hide theirs. What another session started, and
// what was started without the mark to outlive it, is not.
func TestTheEndOfASessionFindsWhatTheAdapterStartedDetached(t *testing.T) {
	const mark = uisession.SessionMark + "=mine"
	script := endSessionScript
	browser, other, emulator := sleeper(t, mark), sleeper(t, uisession.SessionMark+"=mine-too"), sleeper(t)
	// Its child, whose environment is not to be read.
	hiding := exec.Command("sh", "-c", "sleep 60 & echo $!; wait")
	hiding.Env = []string{"PATH=" + os.Getenv("PATH"), mark}
	if runtime.GOOS != "linux" {
		// The script reads Linux's /proc: elsewhere, a folder laid out as it is.
		proc := t.TempDir()
		script = strings.ReplaceAll(script, "/proc", proc)
		write := func(pid int, environment string, mode os.FileMode) {
			folder := filepath.Join(proc, strconv.Itoa(pid))
			if err := os.Mkdir(folder, 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(folder, "environ"), []byte(environment), mode); err != nil {
				t.Fatal(err)
			}
		}
		write(browser.Process.Pid, "HOME=/home/runner\x00"+mark+"\x00", 0o600)
		write(other.Process.Pid, mark+"-too\x00", 0o600)
		write(emulator.Process.Pid, "HOME=/home/runner\x00", 0o600)
		stdout, err := hiding.StdoutPipe()
		if err != nil {
			t.Fatal(err)
		}
		if err := hiding.Start(); err != nil {
			t.Fatal(err)
		}
		var child int
		if _, err := fmt.Fscan(stdout, &child); err != nil {
			t.Fatal(err)
		}
		write(hiding.Process.Pid, mark+"\x00", 0o600)
		write(child, mark+"\x00", 0)
		defer func() {
			if syscall.Kill(child, 0) == nil {
				t.Error("the child that hides its environment still runs")
			}
		}()
		go func() { _ = hiding.Wait() }()
	}
	go func() { _ = browser.Wait() }()
	out, err := exec.Command("sh", "-c", script, "stop", mark).CombinedOutput()
	for _, line := range strings.Split(strings.TrimSpace(string(out)), "\n") {
		// A Linux machine's own (systemd --user) may hide its environment: it is named, as it should be.
		if err != nil || (line != "" && (runtime.GOOS != "linux" || !strings.HasPrefix(line, "unread "))) {
			t.Fatalf("%s %v", out, err)
		}
	}
	if syscall.Kill(browser.Process.Pid, 0) == nil {
		t.Fatal("the browser still runs")
	}
	for name, left := range map[string]*exec.Cmd{"another session's": other, "the emulator": emulator} {
		if syscall.Kill(left.Process.Pid, 0) != nil {
			t.Fatalf("%s was killed", name)
		}
	}
}

// A process whose environment cannot be read and whose parent ended may be the session's: it is printed as
// unread, not passed over, and left alone.
func TestTheEndOfASessionNamesAnOrphanWhoseEnvironmentCannotBeRead(t *testing.T) {
	if runtime.GOOS == "linux" {
		t.Skip("a process of one's own hides its environment there only by a call of its own (prctl)")
	}
	parent := exec.Command("sh", "-c", "sleep 60 > /dev/null 2>&1 & echo $!")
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
	proc := t.TempDir()
	if err := os.Mkdir(filepath.Join(proc, strconv.Itoa(pid)), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(proc, strconv.Itoa(pid), "environ"), nil, 0); err != nil {
		t.Fatal(err)
	}
	said, err := exec.Command("sh", "-c", strings.ReplaceAll(endSessionScript, "/proc", proc), "stop", uisession.SessionMark+"=mine").Output()
	if want := fmt.Sprintf("unread %d sleep 60", pid); err != nil || strings.Join(strings.Fields(string(said)), " ") != want {
		t.Fatalf("%q %v", said, err)
	}
	if syscall.Kill(pid, 0) != nil {
		t.Fatal("what may be another's was killed")
	}
}
