//go:build !windows

package macuser

import (
	"bytes"
	"context"
	"encoding/json"
	"log"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/heavy"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// The port holder's two answers, which the runner's own test reads too.
var portHolderFixtures = filepath.Join("..", "..", "..", "..", "test", "support", "fixtures", "host_agent", "port_holder")

func runStart(told chan struct{}) sandbox.RunStart {
	return sandbox.RunStart{Spec: []byte(`{"run_id":"run-1"}`), Env: map[string]string{"SYMPHONY_RUN_TOKEN": "rt"}, RunnerTree: strings.Repeat("a", 40), ClaudeCodeVersion: "2.1.337",
		Ended: func() { told <- struct{}{} }}
}

func awaitTold(t *testing.T, told chan struct{}) {
	t.Helper()
	select {
	case <-told:
	case <-time.After(10 * time.Second):
		t.Fatal("the runner's end was not told")
	}
}

func lineFrom(lines []string, prefix string, from int) int {
	for i := from; i < len(lines); i++ {
		if strings.HasPrefix(lines[i], prefix) {
			return i
		}
	}
	return -1
}

func TestARunnersEndStopsItsUsersProcessesBeforeTheEndIsTold(t *testing.T) {
	f := newFixture(t)
	box, err := f.driver.Create(context.Background(), spec(t))
	if err != nil {
		t.Fatal(err)
	}
	f.resetArgv()
	told := make(chan struct{}, 1)
	// The end is told only once the user's processes were stopped: argv holds the pkill by then.
	start := runStart(told)
	start.Ended = func() {
		if _, ended := f.driver.RunnerEnd(box); !ended {
			t.Error("the end was told before it was recorded")
		}
		told <- struct{}{}
	}
	if err := f.driver.StartRunner(context.Background(), box, start); err != nil {
		t.Fatal(err)
	}
	awaitTold(t, told)
	argv := f.argv(t)
	launch := lineFrom(argv, "launchctl asuser", 0)
	if launch < 0 || lineFrom(argv, "pkill -KILL -U 501", launch) < 0 {
		t.Fatalf("no pkill of the sandbox user after its runner: %v", argv)
	}
	// pkill's 1 (the user ran nothing) is no failure: the end is the runner's own.
	if end, _ := f.driver.RunnerEnd(box); end.Status != "exit status 0" {
		t.Fatalf("end %+v", end)
	}
	for _, line := range argv {
		if strings.HasPrefix(line, "pkill") && line != "pkill -STOP -U 501" && line != "pkill -KILL -U 501" {
			t.Fatalf("another user's processes were stopped: %q", line)
		}
	}
}

func TestAPkillThatFailsIsLoggedAndTheEndIsToldAllTheSame(t *testing.T) {
	f := newFixture(t)
	var logged bytes.Buffer
	f.driver.Log = log.New(&logged, "", 0)
	box, err := f.driver.Create(context.Background(), spec(t))
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(f.driver.Tools.Pkill, []byte("#!/bin/sh\necho 'pkill: not permitted' >&2\nexit 2\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	told := make(chan struct{}, 1)
	// The start's own clearing fails the same way: it is refused, naming why.
	if err := f.driver.StartRunner(context.Background(), box, runStart(told)); err == nil || !strings.Contains(err.Error(), "stopping what an earlier runner left") {
		t.Fatalf("start %v", err)
	}
	listen(t, f)
	if err := f.driver.StartRunner(context.Background(), box, runStart(told)); err != nil {
		t.Fatal(err)
	}
	awaitTold(t, told)
	if !strings.Contains(logged.String(), "stopping what the runner left") {
		t.Fatalf("log %q", logged.String())
	}
}

func TestStartRunnerStopsWhatADeadRunnerLeftOnlyWhenNoRunnerAnswers(t *testing.T) {
	f := newFixture(t)
	box, err := f.driver.Create(context.Background(), spec(t))
	if err != nil {
		t.Fatal(err)
	}
	// An Android mark no session holds goes with the user's processes.
	mark := f.driver.androidMark(ticket)
	if err := os.WriteFile(mark, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	f.resetArgv()
	told := make(chan struct{}, 2)
	if err := f.driver.StartRunner(context.Background(), box, runStart(told)); err != nil {
		t.Fatal(err)
	}
	awaitTold(t, told)
	argv := f.argv(t)
	if first, launch := lineFrom(argv, "pkill -KILL -U 501", 0), lineFrom(argv, "launchctl asuser", 0); first < 0 || launch < first {
		t.Fatalf("no pkill before the launch: %v", argv)
	}
	if _, err := os.Stat(mark); !os.IsNotExist(err) {
		t.Fatal("the Android mark is kept")
	}

	// A runner answers on the control socket (one the agent did not start, as after its update): its
	// processes are never stopped before a start.
	listen(t, f)
	f.resetArgv()
	if err := f.driver.StartRunner(context.Background(), box, runStart(told)); err != nil {
		t.Fatal(err)
	}
	awaitTold(t, told)
	argv = f.argv(t)
	if launch := lineFrom(argv, "launchctl asuser", 0); launch < 0 || lineFrom(argv[:launch], "pkill", 0) >= 0 {
		t.Fatalf("a live runner's user was pkilled before the start: %v", argv)
	}
}

func TestAStartWaitsForTheLastRunnersEndToBeCleanedUp(t *testing.T) {
	f := newFixture(t)
	box, err := f.driver.Create(context.Background(), spec(t))
	if err != nil {
		t.Fatal(err)
	}
	f.resetArgv()
	// pkill's KILL of the first runner's end (each stop is a STOP, then a KILL) takes a second; every call says itself once done.
	script := "#!/bin/sh\nstate=\"$(dirname \"$(dirname \"$0\")\")/s\"\nn=$(cat \"$state/pkills\" 2> /dev/null || echo 0); n=$((n+1)); echo $n > \"$state/pkills\"\n" +
		"[ $n -eq 4 ] && sleep 1\nprintf 'pkill %s\\n' \"$*\" >> \"$state/argv\"\nexit 1\n"
	if err := os.WriteFile(f.driver.Tools.Pkill, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	told := make(chan struct{}, 2)
	if err := f.driver.StartRunner(context.Background(), box, runStart(told)); err != nil {
		t.Fatal(err)
	}
	// At once, while the first runner's end may still be cleaned up.
	if err := f.driver.StartRunner(context.Background(), box, runStart(told)); err != nil {
		t.Fatal(err)
	}
	awaitTold(t, told)
	awaitTold(t, told)
	argv := f.argv(t)
	second := lineFrom(argv, "launchctl asuser", lineFrom(argv, "launchctl asuser", 0)+1)
	if second < 0 || count(argv[:second], "pkill -KILL") != 3 {
		t.Fatalf("the second runner started before the first one's end was cleaned up: %v", argv)
	}
	// A start whose context ends while it waits is refused.
	f.driver.startCleanup(ticket)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := f.driver.StartRunner(ctx, box, runStart(told)); err == nil {
		t.Fatal("a start that could not wait went on")
	}
}

// A process of the sandbox user that outlives its KILL refuses the ticket's next runner, named; a
// zombie does not.
func TestAStartIsRefusedWhileAProcessOfTheLastRunnerStillRuns(t *testing.T) {
	within := killedWithin
	killedWithin = 50 * time.Millisecond
	t.Cleanup(func() { killedWithin = within })
	f := newFixture(t)
	box, err := f.driver.Create(context.Background(), spec(t))
	if err != nil {
		t.Fatal(err)
	}
	processes := filepath.Join(f.state, "ps")
	_ = os.WriteFile(processes, []byte("  71 S    node server.js --port 80\n  72 Z    (sh)\n"), 0o644)
	told := make(chan struct{}, 1)
	err = f.driver.StartRunner(context.Background(), box, runStart(told))
	if err == nil || !strings.HasSuffix(err.Error(), "pid 71 (node server.js --port 80) of "+user+" still running 50ms after SIGKILL") {
		t.Fatalf("start %v", err)
	}
	_ = os.WriteFile(processes, []byte("  72 Z    (sh)\n"), 0o644)
	if err := f.driver.StartRunner(context.Background(), box, runStart(told)); err != nil {
		t.Fatal(err)
	}
	awaitTold(t, told)
}

func TestOnlyASandboxsUserHasItsProcessesStopped(t *testing.T) {
	f := newFixture(t)
	for _, other := range []account{{name: "admin", uid: "503"}, {name: userName(ticket), uid: "0"}, {name: userName(ticket)}} {
		if err := f.driver.stopUserProcesses(context.Background(), ticket, other); err == nil {
			t.Fatalf("%+v's processes were stopped", other)
		}
	}
	if count(f.argv(t), "pkill") != 0 {
		t.Fatalf("ran %v", f.argv(t))
	}
}

func TestThePortHolderRouteNamesTheProcessListeningOnAPort(t *testing.T) {
	f := newFixture(t)
	handler := f.driver.desktopHandler(ticket)
	get := func(target string) *httptest.ResponseRecorder {
		t.Helper()
		recorder := httptest.NewRecorder()
		handler.ServeHTTP(recorder, httptest.NewRequest(http.MethodGet, target, nil))
		return recorder
	}
	same := func(body []byte, fixture string) {
		t.Helper()
		want, err := os.ReadFile(filepath.Join(portHolderFixtures, fixture))
		if err != nil {
			t.Fatal(err)
		}
		var got, wanted any
		if err := json.Unmarshal(body, &got); err != nil {
			t.Fatalf("%s: %v", body, err)
		}
		_ = json.Unmarshal(want, &wanted)
		if !jsonEqual(got, wanted) {
			t.Fatalf("answer %s, want %s", body, want)
		}
	}

	// Nothing listens: lsof answers 1.
	if answer := get(PortHolderPath + "?port=8090"); answer.Code != http.StatusOK {
		t.Fatalf("none: %d", answer.Code)
	} else {
		same(answer.Body.Bytes(), "none.json")
	}

	_ = os.WriteFile(filepath.Join(f.state, "lsof"), []byte("60263\n60264\n"), 0o644)
	_ = os.WriteFile(filepath.Join(f.state, "ps"), []byte("60263 symphony-run-symphony-SY-46 beam.smp\n"), 0o644)
	f.resetArgv()
	answer := get(PortHolderPath + "?port=8090")
	if answer.Code != http.StatusOK {
		t.Fatalf("holder: %d %s", answer.Code, answer.Body)
	}
	same(answer.Body.Bytes(), "holder.json")
	argv := f.argv(t)
	if !contains(argv, "lsof -nP -iTCP:8090 -sTCP:LISTEN -t") || !contains(argv, "ps -o pgid=,user=,comm= -p 60263") {
		t.Fatalf("ran %v", argv)
	}

	// A holder gone before ps reads it, or one ps cannot describe, is none.
	_ = os.Remove(filepath.Join(f.state, "ps"))
	same(get(PortHolderPath+"?port=8090").Body.Bytes(), "none.json")
	for _, said := range []string{"60263 user\n", "x user beam.smp\n"} {
		_ = os.WriteFile(filepath.Join(f.state, "ps"), []byte(said), 0o644)
		same(get(PortHolderPath+"?port=8090").Body.Bytes(), "none.json")
	}
	for _, said := range []string{"\n", "pid\n"} {
		_ = os.WriteFile(filepath.Join(f.state, "lsof"), []byte(said), 0o644)
		same(get(PortHolderPath+"?port=8090").Body.Bytes(), "none.json")
	}

	_ = os.WriteFile(filepath.Join(f.state, "lsof-fails"), nil, 0o644)
	if answer := get(PortHolderPath + "?port=8090"); answer.Code != http.StatusInternalServerError {
		t.Fatalf("lsof failing: %d", answer.Code)
	}
	for _, target := range []string{PortHolderPath, PortHolderPath + "?port=0", PortHolderPath + "?port=70000", PortHolderPath + "?port=x"} {
		if answer := get(target); answer.Code != http.StatusBadRequest {
			t.Fatalf("%s: %d", target, answer.Code)
		}
	}
	recorder := httptest.NewRecorder()
	handler.ServeHTTP(recorder, httptest.NewRequest(http.MethodPost, PortHolderPath+"?port=8090", nil))
	if recorder.Code != http.StatusMethodNotAllowed {
		t.Fatalf("post: %d", recorder.Code)
	}
}

func jsonEqual(a, b any) bool {
	left, _ := json.Marshal(a)
	right, _ := json.Marshal(b)
	return bytes.Equal(left, right)
}

func TestTheDesktopSocketAnswersHeavySteps(t *testing.T) {
	f := newFixture(t)
	recorder := httptest.NewRecorder()
	f.driver.desktopHandler(ticket).ServeHTTP(recorder, httptest.NewRequest(http.MethodPost, heavy.Path, strings.NewReader(`{}`)))
	if recorder.Code != http.StatusBadRequest || f.driver.HeavySteps() == nil {
		t.Fatalf("answer %d %s", recorder.Code, recorder.Body)
	}
}
