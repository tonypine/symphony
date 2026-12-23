//go:build !windows

package jobvm

import (
	"os"
	"os/exec"
	"runtime"
	"strconv"
	"syscall"
	"testing"
	"time"
)

// The sweep ends, by its mark, every process of the user that carries it, and none that carries another.
func TestTheSweepEndsTheProcessesThatCarryTheMark(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("ps -E is macOS's")
	}
	user := os.Getenv("USER")
	if user == "" {
		t.Skip("no USER")
	}
	// Not /bin/sleep: macOS shows no environment of its own programs, and this test's program is not one of them.
	marked := func(mark string) *exec.Cmd {
		command := exec.Command(os.Args[0], "-test.run=^TestHelperWaitsToBeEnded$")
		command.Env = append(os.Environ(), mark, "SYMPHONY_TEST_WAIT=1")
		if err := command.Start(); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = command.Process.Kill(); _, _ = command.Process.Wait() })
		return command
	}
	job, other := marked("SYMPHONY_JOB=rnr_sweep_1"), marked("SYMPHONY_JOB=rnr_sweep_10")
	// One of macOS's own programs, whose environment ps does not show, in a process group of its own: the group finds it.
	grouped := exec.Command("/bin/sleep", "60")
	grouped.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if err := grouped.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = grouped.Process.Kill(); _, _ = grouped.Process.Wait() })
	ended, groupEnded := make(chan error, 1), make(chan error, 1)
	go func() { _, err := job.Process.Wait(); ended <- err }()
	go func() { _, err := grouped.Process.Wait(); groupEnded <- err }()
	// As removeScript does, the mark is made inside the script, never whole on a command line: the copies of the shell
	// forked for its commands have its command line until they exec.
	said, err := exec.Command("/bin/sh", "-c", sweepFunction+`sweep "$1" "SYMPHONY_JOB=$2" "$3"`, "sweep", user, "rnr_sweep_1", strconv.Itoa(grouped.Process.Pid)).CombinedOutput()
	if err != nil {
		t.Fatalf("%v: %s", err, said)
	}
	select {
	case <-ended:
	case <-time.After(5 * time.Second):
		t.Fatal("the marked process still runs")
	}
	select {
	case <-groupEnded:
	case <-time.After(5 * time.Second):
		t.Fatal("the group's process still runs")
	}
	if err := exec.Command("/bin/kill", "-0", strconv.Itoa(other.Process.Pid)).Run(); err != nil {
		t.Fatalf("the other job's process was ended: %v", err)
	}
}

// TestHelperWaitsToBeEnded is a process for the sweep to end, when SYMPHONY_TEST_WAIT says so.
func TestHelperWaitsToBeEnded(t *testing.T) {
	if os.Getenv("SYMPHONY_TEST_WAIT") != "1" {
		t.Skip("a helper process of TestTheSweepEndsTheProcessesThatCarryTheMark")
	}
	time.Sleep(time.Minute)
}
