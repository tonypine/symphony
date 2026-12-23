//go:build !windows

package macuser

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/desktop"
)

// In a ticket's VM an end-to-end test is built and run by the one user in its own home: under no profile, and with no home
// handed over.
func TestInATicketsVMTheOneUserBuildsAndRunsAnEndToEndTest(t *testing.T) {
	f := newFixture(t)
	f.driver.UseOneAccount(OneAccount{Environment: []string{"HTTPS_PROXY=http://192.168.98.9:3128"}, RunnerMark: "RUNNER=1"})
	home := filepath.Join(f.driver.HomeRoot, DesktopUser)
	macos := filepath.Join(home, "workspace", "macos")
	if err := os.MkdirAll(filepath.Join(macos, "W.xcodeproj"), 0o700); err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(f.driver.VMDesktopHandler(ticket))
	defer server.Close()
	response, err := http.Post(server.URL+"/run/desktop", "application/json",
		strings.NewReader(`{"argv":["xcodebuild","test","-project","W.xcodeproj","-scheme","W"],"cwd":"`+macos+`","timeout":60}`))
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	var result desktop.Result
	if err := json.NewDecoder(response.Body).Decode(&result); err != nil || response.StatusCode != http.StatusOK || result.Status != 0 {
		t.Fatalf("%d %+v %v", response.StatusCode, result, err)
	}
	asUser := ": asuser 502 /opt/symphony/symphony-agent as-user 502 20 --dir " + resolve(macos) + " -- /usr/bin/xcodebuild "
	if !strings.Contains(result.Output, "desktop build"+asUser+"build-for-testing ") || !strings.Contains(result.Output, "desktop job"+asUser+"test-without-building ") {
		t.Fatalf("ran %s", result.Output)
	}
	for _, line := range f.argv(t) {
		if strings.HasPrefix(line, "chmod ") {
			t.Fatalf("a home was handed over: %s", line)
		}
	}
	for _, file := range []string{"build-env", "env"} {
		env, _ := os.ReadFile(filepath.Join(f.state, file))
		for _, want := range []string{"HOME=" + resolve(home), "USER=" + DesktopUser, "HTTPS_PROXY=http://192.168.98.9:3128"} {
			if !strings.Contains("\n"+string(env), "\n"+want+"\n") {
				t.Fatalf("no %s in %s: %s", want, file, env)
			}
		}
	}
}

// What the ticket's runner started runs as the same user as what a UI session left: only the latter is ended at a pass's end.
func TestInATicketsVMWhatTheRunnerStartedIsNoLeftoverOfAPass(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("macOS's own ps")
	}
	f := newFixture(t)
	if err := os.WriteFile(filepath.Join(f.state, "users", DesktopUser), []byte(strconv.Itoa(os.Getuid())+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	f.driver.Tools.Ps = "/bin/ps"
	// A program of the test's own: macOS hides the environment of the system's.
	program := filepath.Join(t.TempDir(), "server")
	source := program + ".go"
	if err := os.WriteFile(source, []byte("package main\nimport \"time\"\nfunc main() { time.Sleep(time.Minute) }\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if said, err := exec.Command("go", "build", "-o", program, source).CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, said)
	}
	start := func(env ...string) desktop.Process {
		command := exec.Command(program)
		command.Env = append([]string{"PATH=/usr/bin"}, env...)
		if err := command.Start(); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = command.Process.Kill(); _ = command.Wait() })
		return desktop.Process{PID: command.Process.Pid}
	}
	runners, left := start("RUNNER=1"), start()
	f.driver.DesktopProcesses = func(context.Context) ([]desktop.Process, error) { return []desktop.Process{runners, left}, nil }
	f.driver.UseOneAccount(OneAccount{RunnerMark: "RUNNER=1"})
	processes, err := f.driver.DesktopProcesses(context.Background())
	if err != nil || len(processes) != 1 || processes[0].PID != left.PID {
		t.Fatalf("to end: %+v, %v; the runner's is %d", processes, err, runners.PID)
	}
}
