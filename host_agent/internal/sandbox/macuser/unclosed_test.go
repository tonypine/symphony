//go:build !windows

package macuser

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/desktop"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

// returningApp is an app of a pass that starts again under another pid each time it is ended, until gone.
type returningApp struct {
	mu   sync.Mutex
	path string
	pid  int
}

func (a *returningApp) list(context.Context) ([]desktop.Process, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.path == "" {
		return nil, nil
	}
	return []desktop.Process{{PID: a.pid, Path: a.path}}, nil
}

func (a *returningApp) signal(_ int, signal syscall.Signal) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	if signal == syscall.SIGKILL {
		a.pid++
	}
	return nil
}

func (a *returningApp) run(path string) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.path = path
}

// liveRunner has the fixture's runner run until the sandbox user's processes are killed.
func liveRunner(t *testing.T, f *fixture) (killed string) {
	t.Helper()
	killed = filepath.Join(f.state, "killed")
	launchctl := f.driver.Tools.Launchctl
	for path, script := range map[string]string{
		launchctl + "-live":  "#!/bin/sh\ncase \"$*\" in *symphony_runner*) while [ ! -f '" + killed + "' ]; do sleep 0.05; done; exit 137 ;; esac\nexec '" + launchctl + "' \"$@\"\n",
		f.driver.Tools.Pkill: "#!/bin/sh\ntouch '" + killed + "'\nexit 0\n",
	} {
		if err := os.WriteFile(path, []byte(script), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	f.driver.Tools.Launchctl = launchctl + "-live"
	return killed
}

func await(t *testing.T, what string, condition func() bool) {
	t.Helper()
	for deadline := time.Now().Add(15 * time.Second); !condition(); time.Sleep(20 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal(what)
		}
	}
}

// A run is cancelled in the middle of a pass: its runner is killed and never ends the pass. The host does,
// through the connection that went with the runner: the desktop is given to no one while the pass's app
// runs, which the host says with the pass's name, and is given back once it is gone.
func TestACancelledRunsPassIsEndedCheckedAndToldByTheHost(t *testing.T) {
	again := unclosedAgainEvery
	unclosedAgainEvery = 50 * time.Millisecond
	t.Cleanup(func() { unclosedAgainEvery = again })
	for name, test := range map[string]struct{ startedBefore, died bool }{
		"a runner this agent started":       {},
		"a runner the agent before started": {startedBefore: true},
		"a runner that died":                {died: true},
	} {
		t.Run(name, func(t *testing.T) {
			f := newFixture(t)
			app := &returningApp{pid: 100}
			f.driver.DesktopProcesses = app.list
			f.driver.sessions().Signal = app.signal
			f.driver.sessions().LeftoverGrace = 10 * time.Millisecond
			node := filepath.Join(f.driver.MiseShared, "installs", "node", "22.11.0", "bin")
			if err := os.MkdirAll(node, 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(node, "node"), nil, 0o755); err != nil {
				t.Fatal(err)
			}
			cachedAdapter(t, f)
			box, err := f.driver.Create(context.Background(), spec(t))
			if err != nil {
				t.Fatal(err)
			}
			told := make(chan struct{}, 100)
			killed := filepath.Join(f.state, "killed")
			if test.startedBefore {
				if err := os.WriteFile(f.driver.Tools.Pkill, []byte("#!/bin/sh\ntouch '"+killed+"'\nexit 0\n"), 0o755); err != nil {
					t.Fatal(err)
				}
			} else {
				liveRunner(t, f)
				if err := f.driver.StartRunner(context.Background(), box, runStart(told)); err != nil {
					t.Fatal(err)
				}
				// The start cleared what an earlier runner left.
				_ = os.Remove(killed)
			}
			connection, _, status, _ := openSession(t, f, `{"adapter":"macos-appium","tree":"`+adapterTree+`","pass_id":"run-1"}`)
			if !strings.Contains(status, "101") {
				t.Fatal(status)
			}
			path := f.driver.home(ticket) + "/QA.app/QA"
			app.run(path)

			go func() {
				// The runner's side of the connection goes with the sandbox user's processes.
				for {
					if _, err := os.Stat(killed); err == nil {
						_ = connection.Close()
						return
					}
					time.Sleep(10 * time.Millisecond)
				}
			}()
			if test.died {
				if err := os.WriteFile(killed, nil, 0o644); err != nil {
					t.Fatal(err)
				}
			} else if err := f.driver.Remove(context.Background(), box); err != nil {
				t.Fatal(err)
			}

			await(t, "the pass's app was not told", func() bool { return len(f.driver.UnclosedPasses()) > 0 })
			passes := f.driver.UnclosedPasses()
			if len(passes) != 1 || passes[0].PassID != "run-1" || passes[0].State != manifest.PassStillRunning || !passes[0].HoldsDesktop || !strings.Contains(passes[0].Detail, path+") still running") {
				t.Fatalf("unclosed %+v", passes)
			}
			// A report does not end it: it is said as long as it is so, and no one is given the desktop.
			f.driver.UnclosedPassesReported()
			if len(f.driver.UnclosedPasses()) != 1 {
				t.Fatal("what still runs was said once")
			}
			// Nor is it offered to any.
			if offered := f.driver.Capabilities()[CapabilityDesktop]; offered != "" {
				t.Fatalf("a held desktop is offered: %s", offered)
			}
			ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
			defer cancel()
			if _, err := f.driver.Desktop.Lock.Take(ctx, manifest.DesktopTurn{}); err == nil {
				t.Fatal("the desktop was given away with the app still on it")
			}
			if !test.startedBefore {
				awaitTold(t, told)
				awaitTold(t, told)
			}

			app.run("")
			await(t, "a pass whose app is gone is not told so", func() bool {
				passes := f.driver.UnclosedPasses()
				return len(passes) == 1 && passes[0].PassID == "run-1" && passes[0].State == manifest.PassGone
			})
			f.driver.UnclosedPassesReported()
			if passes := f.driver.UnclosedPasses(); len(passes) != 0 {
				t.Fatalf("said again: %+v", passes)
			}
			free, cancelFree := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancelFree()
			release, err := f.driver.Desktop.Lock.Take(free, manifest.DesktopTurn{})
			if err != nil {
				t.Fatalf("the desktop was not given back: %v", err)
			}
			if offered := f.driver.Capabilities()[CapabilityDesktop]; offered != DesktopUser {
				t.Fatal("a free desktop is not offered")
			}
			release()
		})
	}
}

// The desktop is held from the sweep after the pass's last session on, and the pass's end told only once its
// runner is gone. Here the runner lives on, so nothing but the hold is known: whoever reports meanwhile names
// the pass with it, and that it is gone once it is.
func TestAPassThatHoldsTheDesktopIsNamedBeforeItsEndIsTold(t *testing.T) {
	f := newFixture(t)
	app := &returningApp{pid: 100}
	f.driver.DesktopProcesses = app.list
	f.driver.sessions().Signal = app.signal
	f.driver.sessions().LeftoverGrace = 10 * time.Millisecond
	node := filepath.Join(f.driver.MiseShared, "installs", "node", "22.11.0", "bin")
	if err := os.MkdirAll(node, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(node, "node"), nil, 0o755); err != nil {
		t.Fatal(err)
	}
	cachedAdapter(t, f)
	if _, err := f.driver.Create(context.Background(), spec(t)); err != nil {
		t.Fatal(err)
	}
	connection, _, status, _ := openSession(t, f, `{"adapter":"macos-appium","tree":"`+adapterTree+`","pass_id":"run-1"}`)
	if !strings.Contains(status, "101") {
		t.Fatal(status)
	}
	path := f.driver.home(ticket) + "/QA.app/QA"
	app.run(path)
	if err := connection.Close(); err != nil {
		t.Fatal(err)
	}

	await(t, "the desktop is not held", func() bool { return f.driver.Desktop.Lock.BlockedBy() != nil })
	for range 2 {
		passes := f.driver.UnclosedPasses()
		if len(passes) != 1 || passes[0].PassID != "run-1" || passes[0].State != manifest.PassStillRunning || !passes[0].HoldsDesktop || !reflect.DeepEqual(passes[0].Programs, []string{path}) {
			t.Fatalf("unclosed %+v", passes)
		}
		f.driver.UnclosedPassesReported()
	}

	app.run("")
	// The runner asks how its pass ended, which looks again.
	if _, err := f.driver.sessions().AwaitEnd(context.Background(), ticket+"/run-1"); err != nil {
		t.Fatal(err)
	}
	if passes := f.driver.UnclosedPasses(); len(passes) != 1 || passes[0].PassID != "run-1" || passes[0].State != manifest.PassGone {
		t.Fatalf("not told gone: %+v", passes)
	}
	f.driver.UnclosedPassesReported()
	if passes := f.driver.UnclosedPasses(); len(passes) != 0 {
		t.Fatalf("said again: %+v", passes)
	}
}

// What holds the desktop is the host's to say whoever left it.
func TestAHostSaysWhatHoldsItsDesktop(t *testing.T) {
	f := newFixture(t)
	f.driver.Desktop.Lock.Block("", uisession.StillRunning{Programs: []string{"/tmp/QA"}, Detail: "QA (pid 7) still running"})
	if got := f.driver.UnclosedPasses(); !reflect.DeepEqual(got, []manifest.UnclosedPass{{State: manifest.PassStillRunning, HoldsDesktop: true, Programs: []string{"/tmp/QA"}, Detail: "QA (pid 7) still running"}}) {
		t.Fatalf("%+v", got)
	}
	f.driver.Desktop.Lock.Block("", uisession.NotChecked{Why: "they could not be listed"})
	if got := f.driver.UnclosedPasses(); len(got) != 1 || got[0].State != manifest.PassNotChecked || !got[0].HoldsDesktop {
		t.Fatalf("%+v", got)
	}
}

// The agent is started again while the app of a pass it had ended still holds the desktop: the pass is still
// named with it, is never said to be gone while it runs, and is once it is gone.
func TestAnAgentStartedAgainStillSaysWhosePassHoldsTheDesktop(t *testing.T) {
	again := unclosedAgainEvery
	unclosedAgainEvery = time.Hour
	t.Cleanup(func() { unclosedAgainEvery = again })
	f := newFixture(t)
	app := &returningApp{pid: 100}
	path := f.driver.home(ticket) + "/QA.app/QA"
	app.run(path)
	kept := []manifest.UnclosedPass{
		{PassID: "run-1", State: manifest.PassStillRunning, HoldsDesktop: true, Programs: []string{path}, Detail: "QA (pid 99) still running"},
		{PassID: "run-2", State: manifest.PassStillRunning, Programs: []string{"emulator"}, Detail: "pid 5 (emulator) still running"},
	}
	data, err := json.Marshal(kept)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Dir(f.driver.unclosedPasses().File), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(f.driver.unclosedPasses().File, data, 0o600); err != nil {
		t.Fatal(err)
	}
	f.driver.DesktopProcesses = app.list
	f.driver.sessions().Signal = app.signal
	f.driver.sessions().LeftoverGrace = 10 * time.Millisecond

	f.driver.SweepDesktop(context.Background())
	passes := f.driver.UnclosedPasses()
	if len(passes) != 2 {
		t.Fatalf("%+v", passes)
	}
	byPass := map[string]manifest.UnclosedPass{}
	for _, pass := range passes {
		byPass[pass.PassID] = pass
	}
	if held := byPass["run-1"]; held.State != manifest.PassStillRunning || !held.HoldsDesktop || strings.Contains(held.Detail, "pid 99") {
		t.Fatalf("%+v", held)
	}
	// What it left elsewhere no one can look for any more.
	if other := byPass["run-2"]; other.State != manifest.PassNotChecked {
		t.Fatalf("%+v", other)
	}
	f.driver.UnclosedPassesReported()

	app.run("")
	await(t, "the pass whose app is gone is not told so", func() bool {
		passes := f.driver.UnclosedPasses()
		return len(passes) == 1 && passes[0].PassID == "run-1" && passes[0].State == manifest.PassGone
	})
}
